using System.Linq.Expressions;
using System.Numerics.Tensors;
using System.Reflection;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Diagnostics;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.SpecialObjects;
using Grasshopper2.Types.Colour;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Files;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon;
using static Rasm.Traversals.GraphSearch;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union ObjectSource(IDocumentObject, Guid, (Guid Id, string Init), ITree) {
    internal Fin<IDocumentObject> Instance
        => this switch {
            IDocumentObject target => Fin.Succ(target),
            Guid id => Emitted(id, init: null),
            ValueTuple<Guid, string>(var id, var init) => Emitted(id, init),
            ITree data => Optional(ObjectProxies.TryEmit<IParameter>(ObjectProxies.StandardParameterIoId(data.Type)))
                .ToFin(Fault.Of(RhinoReason.Mismatched, data.Type)).Map(IDocumentObject (parameter) => {
                    parameter.PersistentDataWeak = data;
                    return parameter;
                }),
            null => Fault.Of(RhinoReason.Missing, nameof(ObjectSource)),
        };

    private static Fin<IDocumentObject> Emitted(Guid id, string? init) => Optional(ObjectProxies.FindById(id)?.Emit(init)).ToFin(Fault.Of(RhinoReason.Declined, id));
}

public sealed class DocumentEdit {
    internal Func<Document, ActionList, IO<Option<HashMap<Guid, Guid>>>> Perform { get; }

    private DocumentEdit(Func<Document, ActionList, IO<Option<HashMap<Guid, Guid>>>> perform) => Perform = perform;

    public static DocumentEdit Of(Func<Document, ActionList, IO<Unit>> perform)
        => new((document, actions) => perform(document, actions).Map(static _ => Option<HashMap<Guid, Guid>>.None));

    public static DocumentEdit Expect(Guid hash)
        => Acting((document, _) => Fault.Unless(document.Hash == hash, RhinoReason.Mismatched, (document.Identity, hash)));

    // --- [OBJECTS]

    public static DocumentEdit Place(ObjectSource source, PointF at)
        => Acting((document, actions) => source.Instance.Bind(target => Placed(document, target, at, actions)));

    public static DocumentEdit Merge(DefinitionSource source, PointF at, PasteBehaviour connections = default)
        => new((document, actions) => IO.lift(() => Located(at)).Bind(_ => Merged(document, source, at, connections, actions)).Map(static mapping => Some(mapping)));

    public static DocumentEdit Delete(ObjectQuery objects) => Over(objects, Deleted);

    private static Fin<Unit> Deleted(Document document, Seq<IDocumentObject> found, ActionList actions)
        => Fault.Unless(found.ForAll(member => document.Objects.Contains(member.InstanceId, ObjectLevel.Primary)), RhinoReason.Invalid, found)
            .Bind(_ => Fault.Unless(document.Methods.DeleteObjects([.. found], wires: null, actions) == found.Count
                && found.ForAll(member => !document.Objects.Contains(member.InstanceId, ObjectLevel.Primary)), RhinoReason.Declined, found));

    public static DocumentEdit Rename(ObjectQuery objects, string name)
        => Each(objects, (member, actions) => string.Equals(member.UserName, name, StringComparison.Ordinal)
            ? unit
            : Recorded(actions, () => member.UserName = name, new RenameAction(member)));

    public static DocumentEdit SetIcon(ObjectQuery objects, IIcon icon)
        => Each(objects, (member, actions) => Recorded(actions, () => member.ModifyIcon(icon), new ModifyIconAction(member)));

    public static DocumentEdit SetActivity(ObjectQuery objects, ObjectActivity activity)
        => Over(objects, (document, found, actions) => Conversions.Known(activity).Map(known => known switch {
            ObjectActivity.Enabled => ignore(document.Methods.EnableObjects([.. found], actions)),
            ObjectActivity.Disabled => ignore(document.Methods.DisableObjects([.. found], actions)),
        }));

    public static DocumentEdit SetDisplay(ObjectQuery objects, ObjectDisplay display)
        => Over(objects, (document, found, actions) => Conversions.Known(display).Map(known => known switch {
            ObjectDisplay.Visible => ignore(document.Methods.ShowObjects([.. found], actions)),
            ObjectDisplay.Hidden => ignore(document.Methods.HideObjects([.. found], actions)),
        }));

    public static DocumentEdit ToggleDisplay(ObjectQuery objects)
        => Over(objects, static (document, found, actions) => ignore(document.Methods.ToggleDisplayObjects([.. found], actions)));

    public static DocumentEdit SetColourOverride(ObjectQuery objects, Option<Colour> colour)
        => Over(objects, (document, found, actions) => ignore(document.Methods.SetColourOverrideObjects([.. found], colour.ValueUnsafe(), actions)));

    public static DocumentEdit Set<TObject, T>(
        ObjectQuery objects, Expression<Func<TObject, T>> property, T value, Effects response = Effects.ExpireSolution, bool extend = true) where TObject : IDocumentObject
        => property.Body is MemberExpression { Expression: ParameterExpression receiver, Member: PropertyInfo { CanRead: true, CanWrite: true } member }
            && receiver == property.Parameters[0]
            ? Each(objects, (target, actions) => target is TObject
                ? Recorded(actions, () => member.SetValue(target, value), new PropertyAction(target, member.Name, response, extend))
                : Fault.Of(RhinoReason.Mismatched, (target.InstanceId, typeof(TObject))))
            : Acting((_, _) => Fault.Of(RhinoReason.Unsupported, property));

    public static DocumentEdit SetCustomValue(
        ObjectQuery objects, string key, Action<KeyedValues> write, Effects response = Effects.ExpireSolution, Guid gesture = default)
        => Custom(objects, key, write, response, Gesture(gesture));

    public static Fin<DocumentEdit> SetValue<T>(ObjectQuery objects, StoredValueKey<T> key, T value, Guid gesture = default) where T : notnull
        => key.Print(value).Map(text => Custom(objects, key.Name, values => values.Set(key.Name, text), Effects.ExpireSolution, Gesture(gesture), key.Replaceable));

    private static DocumentEdit Custom(ObjectQuery objects, string key, Action<KeyedValues> write, Effects response, Guid gesture, Func<KeyedValues, Fin<Unit>>? allowed = null)
        => Each(objects, (member, actions) => (allowed?.Invoke(member.CustomValues) ?? unit)
            .Bind(_ => Recorded(actions, () => write(member.CustomValues), new GestureAction(new CustomValueAction(member, key, response), gesture))));

    // --- [ARRANGEMENT]

    public static DocumentEdit Move(ObjectQuery objects, SizeF by)
        => Over(objects, (document, found, actions) => Fault.Unless(float.IsFinite(by.Width) && float.IsFinite(by.Height), RhinoReason.Invalid, by)
            .Map(_ => Landed(by == SizeF.Empty ? [] : ObjectPlacement.Movable(document, found).Map(member => (member, member.Attributes.Pivot + by)), actions)));

    public static DocumentEdit Resize(ObjectQuery objects, SizeF to, bool makeRoom = false)
        => Over(objects, (document, found, actions) => Fault.Unless(
                to is { Width: >= 0f and < float.PositiveInfinity, Height: >= 0f and < float.PositiveInfinity }, RhinoReason.Invalid, to)
            .Bind(_ => found.FoldM(unit, (_, member) => Conversions.Cast<IResizableAttributes>(member.Attributes, member.InstanceId)
                .Bind(resizable => resizable.Size.Equals(to) ? unit : Recorded(actions, () => {
                    RectangleF before = member.Attributes.Bounds;
                    resizable.Size = to;
                    if (makeRoom) {
                        member.Attributes.Layout(Shape.Default);
                        document.Methods.MakeRoom(before, member.Attributes.Bounds, actions);
                    }
                }, new ResizeAction(member)))).As()));

    public static DocumentEdit Arrange(ObjectQuery objects, params Seq<ObjectPlacement> placements)
        => Over(objects, (document, found, actions) => Landed(ObjectPlacement.Arranged(document, found, placements, SnappingSettings.Current), actions));

    private static Unit Landed(Seq<(IDocumentObject Object, PointF Pivot)> moves, ActionList actions)
        => moves.Strict().Iter(move => {
            actions.Add(new PivotAction(move.Object));
            move.Object.Attributes.Pivot = move.Pivot;
        });

    public static DocumentEdit Group(ObjectQuery objects, string name, Option<OpenColor.Family> colour = default)
        => Over(objects, (document, found, actions) => colour.Traverse(Conversions.Known).As()
            .Bind(known => Conversions.Required(document.Methods.GroupObjects([.. found], name, known.ToNullable(), actions), subject: name))
            .Map(static _ => unit));

    public static DocumentEdit Cluster(ObjectQuery objects)
        => Over(objects, static (document, found, actions) => document.Methods.CanCreateCluster(found, out string whyNot)
            ? Conversions.Required(document.Methods.ClusterObjects([.. found], actions), subject: found).Map(static _ => unit)
            : Fault.Of(RhinoReason.Declined, whyNot));

    public static DocumentEdit Chain(ObjectQuery objects)
        => Over(objects, static (document, found, actions) =>
            from eligible in Fault.Unless(found.Count >= 2 && found.ForAll(static member => member.ParentObject is null
                && member is not (IPin or IPinCushion { Pins.Count: > 0 }) && Grasshopper2.Components.Standard.Chain.IsChainObject(member)), RhinoReason.Declined, found)
            let graph = new Connectivity(found)
            from first in toSeq(graph.ObjectNodes).Find(node => !graph.FindImmediateInputs(node).Any()).ToFin(Fault.Of(RhinoReason.Declined, found))
            let links = first.Cons(toSeq(graph.FindAllOutputs(first))).Strict()
            from connected in Fault.Unless(links.Count == found.Count && !graph.FindImmediateOutputs(links[^1]).Any()
                && links.Zip(links.Tail).ForAll(static pair => pair.First.Out.SequenceEqual([pair.Second.Id]) && pair.Second.In.SequenceEqual([pair.First.Id])),
                RhinoReason.Declined, found)
            let ordered = links.Map(link => document.Objects.Find(link.Id)).ToArray()
            let chain = new Grasshopper2.Components.Standard.Chain(first.Id, links[^1].Id, ordered)
            from complete in Fault.Unless(chain.InnerDocument.Objects.Count == ordered.Length, RhinoReason.Declined, found)
            from placed in Placed(document, chain, ordered.Select(static link => link.Attributes.Bounds).Aggregate(RectangleF.Union).Center, actions)
            from inputs in Transferred(document, chain, ordered[0], Side.Input, actions)
            from outputs in Transferred(document, chain, ordered[^1], Side.Output, actions)
            from deleted in Deleted(document, found, actions)
            select unit);

    public static DocumentEdit Pin(IPin pin, IDocumentObject to, Option<int> at = default)
        => Acting((document, actions) =>
            from attached in Local(document, pin)
            from located in Member(document, to)
            from cushion in Conversions.Cast<IPinCushion>(to, to.InstanceId)
            from fits in Fault.Unless(Pins.CanBeAttachedTo(attached, to), RhinoReason.Mismatched, (to.InstanceId, pin.InstanceId))
            from pinned in Fault.Unless(Pins.Pin(attached, to, at.IfNone(cushion.Pins.AboveCount), actions) || Pins.BothAgree(attached, to),
                RhinoReason.Declined, (to.InstanceId, pin.InstanceId))
            select unit);

    public static DocumentEdit Unpin(IPin pin)
        => Acting((document, actions) => Local(document, pin)
            .Bind(attached => Fault.Unless(Pins.Unpin(attached, actions), RhinoReason.Declined, pin.InstanceId)));

    private static Fin<IPin> Local(Document document, IPin pin)
        => Conversions.Cast<IPin>(document.Objects.Find(pin.InstanceId), pin.InstanceId)
            .Bind(held => Fault.Unless((pin.Document is null || pin.Document == document) && (held.PinningTarget == Guid.Empty || Pins.BothAgree(held, Pins.FindObject(held, document))),
                RhinoReason.Invalid, pin.InstanceId).Map(_ => held));

    // --- [DATA]

    public static DocumentEdit SetData(IParameter parameter, ITree data, Option<ITree> expected = default, Guid gesture = default) {
        Guid extending = Gesture(gesture);
        return Acting((document, actions) => Assigned(document, parameter, data, expected, extending, actions));
    }

    public static DocumentEdit SetData<T>(IParameter<T> parameter, Func<Tree<T>, Fin<Tree<T>>> change, Guid gesture = default) where T : notnull {
        Guid extending = Gesture(gesture);
        return Acting((document, actions) =>
            from located in Member(document, parameter)
            from writable in Fault.Unless(!parameter.IsDriven(), RhinoReason.Unwritable, parameter.InstanceId)
            let before = parameter.PersistentData
            from after in change(before)
            from assigned in ReferenceEquals(before, after) ? unit : Assigned(document, parameter, after, Some<ITree>(before), extending, actions)
            select unit);
    }

    public static DocumentEdit DeleteData(ObjectQuery objects)
        => Over(objects, static (document, found, actions) => ignore(document.Methods.DeleteObjectData([.. found], actions)));

    public static DocumentEdit SetModifiers(ObjectQuery objects, Func<Modifiers, Modifiers> change)
        => Each(objects, (member, actions) => Conversions.Cast<IParameter>(member, member.InstanceId)
            .Bind(parameter => Recorded(actions, () => parameter.Modifiers = change(parameter.Modifiers), new ParameterModifierAction(parameter))));

    public static DocumentEdit SetExpression(ObjectQuery objects, Option<string> expression) {
        Option<string> text = expression.Filter(static value => !string.IsNullOrWhiteSpace(value));
        return Each(objects, (member, actions) => Conversions.Cast<AbstractParameter>(member, member.InstanceId)
            .Bind(parameter => Recorded(actions,
                () => (parameter.ExpressionText, parameter.ExpressionEnabled) = (text.ValueUnsafe(), text.IsSome),
                new ExpressionTextAction(parameter), new ExpressionEnabledAction(parameter))));
    }

    // --- [PARAMETERS]

    public static DocumentEdit AddParameter(Component component, IParameter parameter, Side side, int at)
        => Sided(component, side, (known, actions) => {
            ComponentParameters ports = component.Parameters;
            (int Count, Action<IParameter, int, ActionList> Insert) target = known is Side.Input ? (ports.InputCount, ports.AddInput) : (ports.OutputCount, ports.AddOutput);
            return Available(component.Document, parameter).Bind(_ => Conversions.Within(at, target.Count + 1))
                .Bind(_ => Try.lift(() => target.Insert(parameter, at, actions)).Run());
        });

    public static DocumentEdit CreateParameter(Component component, Side side, int at)
        => Sided(component, side, (known, actions) => Varied(component, known, at, component.CanCreateParameter, component.DoCreateParameter, actions));

    public static DocumentEdit RemoveParameter(Component component, IParameter parameter)
        => Acting((document, actions) => Member(document, component).Bind(_ =>
            (component.Parameters.IndexOfInput(parameter), component.Parameters.IndexOfOutput(parameter)) switch {
                ( >= 0 and var index, _) => Removed(component, Side.Input, index, actions),
                (_, >= 0 and var index) => Removed(component, Side.Output, index, actions),
                _ => Fault.Of(RhinoReason.OutOfRange, (component.InstanceId, parameter.InstanceId)),
            }));

    public static DocumentEdit ShowParameter(Component component, IParameter parameter, bool shown)
        => Acting((document, actions) => Member(document, component).Bind(_ => Conversions.Cast<ModularComponent>(component, component.Nomen.Name))
            .Bind(modular => Seq(modular.ModularInputs, modular.ModularOutputs)
                .Choose(list => Conversions.Present(list.IndexOf(parameter)).Map(index => (List: list, Index: index)))
                .Head.ToFin(Fault.Of(RhinoReason.OutOfRange, (component.InstanceId, parameter.InstanceId))))
            .Bind(found => {
                Action<int, ActionList> change = shown ? found.List.Show : found.List.Hide;
                change(found.Index, actions);
                return Fault.Unless(found.List.IsVisible(found.Index) == shown, RhinoReason.Declined, (component.InstanceId, parameter.InstanceId, shown));
            }));

    public static DocumentEdit SortParameters(Component component, Side side, Func<IParameter, double> rank)
        => Sided(component, side, (known, actions) => {
            ComponentParameters parameters = component.Parameters;
            double[] ranks = [.. (known is Side.Input ? parameters.Inputs : parameters.Outputs).Select(rank)];
            return Fault.Unless(ranks.Length is 0 || TensorPrimitives.IsFiniteAll(ranks), RhinoReason.Invalid, known).Map(_ => {
                actions.Add(new ParameterOrderAction(component, known));
                Action<double[]> sort = known is Side.Input ? parameters.SortInputs : parameters.SortOutputs;
                sort(ranks);
                return unit;
            });
        });

    // --- [WIRES]

    public static DocumentEdit Connect(IParameter source, IParameter target, int atSource = int.MaxValue, int atTarget = int.MaxValue)
        => Acting((document, actions) =>
            from left in Member(document, source)
            from right in Member(document, target)
            from distinct in Fault.Unless(source != target, RhinoReason.Invalid, source.InstanceId)
            from linked in Linked(source, target, actions, atSource, atTarget)
            select unit);

    public static DocumentEdit Disconnect(params Seq<WireEnds> wires)
        => Acting((document, actions) => wires.Distinct().FoldM(unit, (_, ends) => Existing(document, ends).Bind(held => Cut(document, held.Wire, actions))).As());

    public static DocumentEdit Isolate(ObjectQuery objects, bool pins, bool inputs, bool outputs)
        => Over(objects, (_, found, actions) => {
            Seq<IDocumentObject> members = found + Reach(found, static current => current.Bind(static member => toSeq(member.ChildrenObjects))).Strict();
            System.Collections.Generic.HashSet<Guid> omit = [.. members.Map(static member => member.InstanceId)];
            Seq<IParameter> parameters = toSeq(members.OfType<IParameter>()).Strict();
            return (pins
                ? toSeq(members.OfType<IPinCushion>().SelectMany(static cushion => cushion.Pins.AboveAndBelow).Where(pin => !omit.Contains(pin.InstanceId))
                    .Concat(members.OfType<IPin>().Where(pin => pin.PinningTarget != Guid.Empty && !omit.Contains(pin.PinningTarget)))
                    .DistinctBy(static pin => pin.InstanceId)).Strict()
                : []).Iter(pin => ignore(Pins.Unpin(pin, actions)))
                .Return(inputs ? parameters : []).Iter(target => ignore(Connections.DisconnectAllInputsExcept(target, omit, actions)))
                .Return(outputs ? parameters : []).Iter(source => ignore(Connections.DisconnectAllOutputsExcept(source, omit, actions)));
        });

    public static DocumentEdit Insert(IParameter inserted, WireEnds wire, Option<PointF> at = default)
        => Insert(wire, at, _ => (inserted, inserted));

    public static DocumentEdit Split(WireEnds wire, string? name = null, Option<PointF> at = default)
        => Insert(wire, at, source => {
            Shout shout = new() { UserName = (Conversions.Present(name) || Conversions.Present(source.DisplayName)).IfNone(source.Nomen.Name) };
            return (shout, new Listen { UserName = shout.InstanceId.ToString() });
        });

    private static DocumentEdit Insert(WireEnds wire, Option<PointF> at, Func<IParameter, (IParameter Inlet, IParameter Outlet)> via)
        => Acting((document, actions) =>
            from held in Existing(document, wire)
            let pair = via(held.Source)
            from free in Unwired(pair.Inlet)
            from position in at.Match(Some: static point => point, None: () => Midpoint(held.Source, held.Target))
            from placed in pair.Inlet == pair.Outlet
                ? Placed(document, pair.Inlet, position, actions)
                : Placed(document, pair.Inlet, Beside(pair.Inlet, position, Side.Input), actions)
                    .Bind(_ => Placed(document, pair.Outlet, Beside(pair.Outlet, position, Side.Output), actions))
            from removed in Cut(document, held.Wire, actions)
            from first in Linked(held.Source, pair.Inlet, actions, held.Wire.SourceIndex, 0)
            from second in Linked(pair.Outlet, held.Target, actions, 0, held.Wire.TargetIndex)
            select unit);

    public static DocumentEdit Insert(IParameter inserted, IParameter beside, Side side)
        => Acting((document, actions) =>
            from known in Conversions.Known(side)
            from located in Member(document, beside)
            from ends in Conversions.Required(beside.Attributes as IParameterAttributes, subject: beside.Nomen.Name)
            from free in Unwired(inserted)
            from peers in Peers(document, beside, known)
            from placed in Placed(document, inserted, Beside(inserted, known is Side.Input ? ends.Inlet : ends.Outlet, known), actions)
            from moved in Transferred(peers, beside, inserted, known, actions)
            let pair = known is Side.Input ? (Source: inserted, Target: beside) : (Source: beside, Target: inserted)
            from linked in Linked(pair.Source, pair.Target, actions)
            select unit);

    public static DocumentEdit Splice(IParameter middle)
        => Replacing(middle, (_, sources, targets, actions) =>
            from paired in Fault.Unless(!sources.IsEmpty && !targets.IsEmpty
                && !sources.IntersectBy(targets.Map(static target => target.InstanceId), static source => source.InstanceId).Any(),
                RhinoReason.Invalid, middle.InstanceId)
            from wired in (from right in targets from left in sources select (Left: left, Right: right))
                .FoldM(unit, (_, pair) => Linked(pair.Left, pair.Right, actions, replacing: middle)).As()
            select unit);

    public static DocumentEdit Retype(IParameter relay, StateAspects aspects = StateAspects.Revertable)
        => Replacing(relay, (document, sources, targets, actions) =>
            from typed in Conversions.Required(ObjectProxies.CreateOverlappingParameter(sources.IsEmpty ? targets : sources), subject: relay.InstanceId)
            from copied in Try.lift(() => {
                typed.UserName = relay.UserName;
                AbstractParameter.SiphonProperties(relay, typed, aspects);
            }).Run()
            from placed in Placed(document, typed, relay.Attributes.Bounds.Center, actions)
            from migrated in Transferred(sources, relay, typed, Side.Input, actions)
            from forwarded in Transferred(targets, relay, typed, Side.Output, actions)
            select unit);

    // --- [RECORDING]

    private static DocumentEdit Acting(Func<Document, ActionList, Fin<Unit>> act) => Of((document, actions) => IO.lift(() => act(document, actions)));

    private static DocumentEdit Over(ObjectQuery objects, Func<Document, Seq<IDocumentObject>, ActionList, Fin<Unit>> change)
        => Acting((document, actions) => objects.Resolved(document).Bind(found => change(document, found, actions)));

    private static DocumentEdit Each(ObjectQuery objects, Func<IDocumentObject, ActionList, Fin<Unit>> change)
        => Over(objects, (_, found, actions) => found.FoldM(unit, (_, member) => change(member, actions)).As());

    private static DocumentEdit Sided(Component component, Side side, Func<Side, ActionList, Fin<Unit>> change)
        => Acting((document, actions) => Member(document, component).Bind(_ => Conversions.Known(side)).Bind(known => change(known, actions)));

    private static Fin<Unit> Recorded(ActionList actions, System.Action change, params Seq<Grasshopper2.Undo.Action> undo) {
        undo.Iter(actions.Add);
        return Try.lift(change).Run();
    }

    private static Guid Gesture(Guid gesture) => Conversions.Present(gesture).IfNone(Guid.NewGuid);

    private static Fin<Unit> Assigned(Document document, IParameter parameter, ITree data, Option<ITree> expected, Guid gesture, ActionList actions)
        => from located in Member(document, parameter)
           from current in Fault.Unless(expected.ForAll(before => ReferenceEquals(before, parameter.PersistentDataWeak) && !parameter.IsDriven()),
               RhinoReason.Declined, parameter.InstanceId)
           from stored in parameter is NumberSliderObject slider ? Slid(slider, data, gesture, actions)
               : Recorded(actions, () => parameter.PersistentDataWeak = data, new PersistentDataAction(parameter, gesture))
           select parameter.ParentObject is IDeclaredHost host ? host.Host.Assigned(actions) : unit;

    private static Fin<Unit> Slid(NumberSliderObject slider, ITree data, Guid gesture, ActionList actions)
        => from pear in Conversions.Required(data.LeafCount is 1 ? data.Pears[0] : null, subject: slider.InstanceId)
           from value in pear.Item is decimal exact ? exact : pear.Converted<double>(slider.InstanceId)
               .Bind(static number => Try.lift(() => decimal.CreateChecked(number.Item)).Run()
                   .MapFail(error => Fault.Of(double.IsFinite(number.Item) ? RhinoReason.OutOfRange : RhinoReason.Invalid, number.Item, inner: error)))
           from moved in Recorded(actions, () => slider.InternalSlider.SetLimits(slider.InternalNumber.WithValue(value)),
               new GestureAction(new NumberSliderObject.SliderNumberUndoAction(slider), gesture))
           select unit;

    // --- [PLACING]

    internal static Fin<Unit> Member(Document document, IDocumentObject member)
        => Fault.Unless(member.Document == document && (ReferenceEquals(document.Objects.Find(member.InstanceId), member)
                || (member is IPin pin && document.Objects.Pins.Any(held => ReferenceEquals(held, pin)))),
            RhinoReason.Invalid, (document.Identity, member.InstanceId, member.Document?.Identity));

    private static Fin<Unit> Located(PointF at) => Fault.Unless(float.IsFinite(at.X) && float.IsFinite(at.Y), RhinoReason.Invalid, at);

    internal static Fin<T> Added<T>(Document document, T target, PointF? point = null) where T : IDocumentObject
        => Try.lift(() => point is { } at ? document.Objects.Add(target, at) : document.Objects.Add(target)).Run()
            .MapFail(error => error.HasException<LoggedException>() ? Fault.Of(RhinoReason.Declined, target.Nomen.Name, inner: error) : error)
            .Bind(success => Fault.Unless(success, RhinoReason.Declined, target.Nomen.Name)).Map(_ => target);

    private static Fin<Unit> Added(Document document, IDocumentObject target, ActionList actions, PointF? point = null) {
        CreateObjectAction undo = new(GrasshopperIO.IO.GetIoId(target.GetType()), target.InstanceId, point ?? target.Attributes.Bounds.Center);
        Fin<IDocumentObject> added = Added(document, target, point);
        Optional(document.Objects.Find(target.InstanceId)).Filter(item => ReferenceEquals(item, target)).Iter(_ => actions.Add(undo));
        return added.Map(static member => fun(member.SetCreationInfo)());
    }

    private static Fin<Unit> Available(Document document, IDocumentObject member)
        => Fault.Unless(member.Document is null && member.ParentObject is null, RhinoReason.Declined, member.InstanceId)
            .Bind(_ => Fault.Unless(!member.EntireFamily.Any(item => document.Objects.Contains(item.InstanceId, ObjectLevel.Both)), RhinoReason.Repeated, member.InstanceId));

    private static Fin<Unit> Placed(Document document, IDocumentObject member, PointF at, ActionList actions) {
        Fin<Unit> Paired(JumpObject jump) {
            jump.Attributes.Layout(Shape.Default);
            float offset = (jump.Attributes.Bounds.Width + SnappingSettings.Current.HorizontalGapSize) / 2f;
            JumpObject twin = new() { Colour = jump.Colour, Family = Guid.NewGuid(), Order = 1 };
            (jump.Family, jump.Order) = (twin.Family, 0);
            return Added(document, jump, actions, at.Move(-offset, 0f)).Bind(_ => Added(document, twin, actions, at.Move(offset, 0f)));
        }

        return Located(at).Bind(_ => Available(document, member))
            .Bind(_ => member is JumpObject jump && jump.Family == Guid.Empty ? Paired(jump) : Added(document, member, actions, at));
    }

    private static IO<HashMap<Guid, Guid>> Merged(Document document, DefinitionSource content, PointF point, PasteBehaviour connections, ActionList actions) {
        IO<HashMap<Guid, Guid>> Transfer(Document merged) => IO.lift(() => {
            ObjectList source = merged.Objects;
            Fin<Unit> Move(IDocumentObject member)
                => Fault.Unless(source.Remove(member), RhinoReason.Declined, member.InstanceId).Bind(_ => {
                    member.Document = null;
                    return Added(document, member, actions);
                });

            Seq<IDocumentObject> members = toSeq(source.Forwards).Strict();
            HashMap<Guid, Guid> mapping = toHashMap(source.ChangeAllIds().Select(static pair => (pair.Key, pair.Value)));
            toSeq(source.ForwardsOfT<Listen>()).Filter(Relationship.Local).Iter(listen => mapping.Find(listen.ShoutId)
                .Filter(id => source.Find(id) is Shout).Iter(id => listen.UserName = id.ToString()));
            JumpObject.AppendToLoops(document.Objects, source);
            members.Iter(static member => member.Attributes.Layout(Shape.Default));
            PointF offset = point - source.AttributeBounds.Center;
            toSeq(source.Attributes).Iter(attributes => attributes.Move(offset.X, offset.Y));
            return Fault.Unless(!members.IsEmpty, RhinoReason.Declined, document.Identity)
                .Bind(_ => members.FoldM(unit, (_, member) => Move(member)).As()).Map(_ => {
                    members.Bind(static member => toSeq(member.EntireFamily.OfType<IParameter>())).Iter(parameter => {
                        document.Objects.RepairInputs(parameter, connections.HasFlag(PasteBehaviour.ReinstateInputs), actions);
                        document.Objects.RepairOutputs(parameter, connections.HasFlag(PasteBehaviour.ReinstateOutputs), actions);
                    });
                    document.Objects.RepairPins();
                    return mapping;
                });
        }).OnMainThread;

        return Document.Open(content, content.Borrowed ? new Opening { Blocking = [document] } : null)
            .Bind(original => content.Borrowed ? DefinitionFiles.Snapshot(original, FileContents.Minimal, document).Bind(Transfer) : Transfer(original)).Bracket();
    }

    private static PointF Beside(IParameter added, PointF anchor, Side side) {
        added.Attributes.Layout(Shape.Default);
        SizeF offset = new(SnappingSettings.Current.HorizontalGapSize + added.Attributes.Bounds.Width / 2f, 0f);
        return side is Side.Input ? anchor - offset : anchor + offset;
    }

    private static Fin<PointF> Midpoint(IParameter source, IParameter target)
        => (source.Attributes, target.Attributes) switch {
            (IParameterAttributes { Outlet: var outlet }, IParameterAttributes { Inlet: var inlet })
                => new PointF(float.Lerp(outlet.X, inlet.X, 0.5f), float.Lerp(outlet.Y, inlet.Y, 0.5f)),
            _ => Fault.Of(RhinoReason.Missing, (source.InstanceId, target.InstanceId)),
        };

    // --- [WIRING]

    private static Fin<(IParameter Source, IParameter Target, WireData Wire)> Existing(Document document, WireEnds ends)
        => WireGraph.Endpoints(document, ends)
            .Bind(static pair => Conversions.Present(WireData.TryCreate(pair.Source, pair.Target, out WireData wire), (pair.Source, pair.Target, Wire: wire)))
            .ToFin(Fault.Of(RhinoReason.Missing, ends));

    private static Fin<Unit> Cut(Document document, WireData wire, ActionList actions) => Fault.Unless(wire.TryDisconnect(document, actions), RhinoReason.Declined, wire);

    private static DocumentEdit Replacing(IParameter relay, Func<Document, Seq<IParameter>, Seq<IParameter>, ActionList, Fin<Unit>> replace)
        => Acting((document, actions) =>
            from located in Member(document, relay)
            from floating in Fault.Unless(relay.Kind is Kind.Floating, RhinoReason.Invalid, (relay.InstanceId, relay.Kind))
            from sources in Peers(document, relay, Side.Input)
            from targets in Peers(document, relay, Side.Output)
            from replaced in replace(document, sources, targets, actions)
            from deleted in Deleted(document, [relay], actions)
            select unit);

    private static Fin<Unit> Unwired(IParameter parameter)
        => Fault.Unless(parameter.Document is null && parameter.ParentObject is null && parameter.Kind is Kind.Floating
            && parameter.Inputs.Count is 0 && parameter.Outputs.Count is 0, RhinoReason.Invalid, parameter.InstanceId);

    private static Fin<Unit> Linked(IParameter source, IParameter target, ActionList actions,
        int atSource = int.MaxValue, int atTarget = int.MaxValue, IParameter? replacing = null) {
        (int Current, int Desired) Position(Connections links, Guid id, int requested) {
            int current = links.IndexOf(id);
            return (current, current switch {
                >= 0 when requested is int.MaxValue => current,
                >= 0 => int.Clamp(requested, 0, links.Count - 1),
                _ => replacing is null ? requested : links.IndexOf(replacing.InstanceId),
            });
        }

        (int output, int left) = Position(source.Outputs, target.InstanceId, atSource);
        (int input, int right) = Position(target.Inputs, source.InstanceId, atTarget);
        bool connected = output >= 0;
        return (connected, input >= 0) switch {
            (true, true) when output == left && input == right => unit,
            (true, false) or (false, true) => Fault.Of(RhinoReason.Invalid, (source.InstanceId, target.InstanceId, output, input)),
            _ => Fault.Unless((!connected || Connections.Disconnect(source, target, actions))
                && Connections.Connect(source, target, left, right, actions), RhinoReason.Declined, (source.InstanceId, target.InstanceId)),
        };
    }

    private static Fin<Seq<IParameter>> Peers(Document document, IParameter parameter, Side side)
        => toSeq((side is Side.Input ? parameter.Inputs : parameter.Outputs).Forwards).Traverse(id =>
            from peer in Conversions.Required(document.Objects.FindParameter(id), subject: id)
            let pair = side is Side.Input ? (Source: peer, Target: parameter) : (Source: parameter, Target: peer)
            from connected in Fault.Unless(WireData.TryCreate(pair.Source, pair.Target, out _), RhinoReason.Missing, new WireEnds(pair.Source.InstanceId, pair.Target.InstanceId))
            select peer).As();

    private static Fin<Unit> Transferred(Seq<IParameter> peers, IParameter original, IParameter replacement, Side side, ActionList actions)
        => peers.FoldM(unit, (_, peer) => Fault.Unless(side is Side.Input
            ? Connections.ReplaceTarget(peer, original, replacement, actions)
            : Connections.ReplaceSource(original, replacement, peer, actions), RhinoReason.Declined, (original.InstanceId, peer.InstanceId))).As();

    private static Fin<Unit> Transferred(Document document, Grasshopper2.Components.Standard.Chain chain, IDocumentObject end, Side side, ActionList actions) {
        Func<IDocumentObject, IParameter[]> ports = side is Side.Input
            ? Grasshopper2.Components.Standard.Chain.ObjectInputs : Grasshopper2.Components.Standard.Chain.ObjectOutputs;
        IParameter[] originals = ports(end);
        IParameter[] replacements = ports(chain);
        return from copy in Conversions.Required(chain.InnerDocument.Objects.Find(end.InstanceId), subject: end.InstanceId)
               from matched in Fault.Unless(originals.Length == replacements.Length, RhinoReason.Mismatched, (end.InstanceId, side))
               let cleared = toSeq(ports(copy)).Iter(port => (side is Side.Input ? port.Inputs : port.Outputs).Mimic([]))
               from moved in toSeq(originals.Zip(replacements)).FoldM(unit, (_, pair) =>
                   Peers(document, pair.First, side).Bind(peers => Transferred(peers, pair.First, pair.Second, side, actions))).As()
               select unit;
    }

    // --- [SIDES]

    private static Fin<Unit> Varied(Component component, Side side, int index, Func<Side, int, bool> allowed, Action<Side, int, ActionList> perform, ActionList actions)
        => Fault.Unless(allowed(side, index), RhinoReason.Declined, (component.InstanceId, side, index)).Map(_ => {
            perform(side, index, actions);
            return unit;
        });

    private static Fin<Unit> Removed(Component component, Side side, int index, ActionList actions) {
        Action<int, ActionList> remove = side is Side.Input ? component.Parameters.RemoveInput : component.Parameters.RemoveOutput;
        return component.SupportsVariableParameters
            ? Varied(component, side, index, component.CanRemoveParameter, component.DoRemoveParameter, actions)
            : Try.lift(() => remove(index, actions)).Run();
    }
}

[GrasshopperIO.IoId("4f0c5d63-9b1e-4f43-8d0e-2a7c6b5e91d4")]
internal sealed class GestureAction : ObjectAction {
    private ObjectAction Inner { get; }
    private Guid Gesture { get; }

    internal GestureAction(ObjectAction inner, Guid gesture) : base(inner.Id, inner.Response) => (Inner, Gesture) = (inner is GestureAction wrapped ? wrapped.Inner : inner, gesture);

    internal static Grasshopper2.Undo.Action Original(Grasshopper2.Undo.Action action)
        => action is GestureAction wrapped ? Original(wrapped.Inner) : action;

    public GestureAction(GrasshopperIO.IReader reader) : base(reader) => (Inner, Gesture) = (reader.Storable<ObjectAction>(nameof(Inner)), reader.Guid128(nameof(Gesture)));

    public override void Store(GrasshopperIO.IWriter writer) {
        base.Store(writer);
        writer.Guid128(nameof(Gesture), Gesture);
        writer.Storable(nameof(Inner), Inner);
    }

    public override bool Extends(Grasshopper2.Undo.Action action) => action is GestureAction { Gesture: var gesture, Inner: var inner } && gesture == Gesture && Inner.Extends(inner);

    protected override void PrepareUndoInternal(Document doc, IDocumentObject obj) => _ = Inner.PrepareUndo(doc) ? unit : throw UndoException.CannotUndo;

    protected override void PerformUndoInternal(Document doc, IDocumentObject obj) => _ = Inner.PerformUndo(doc) ? unit : throw UndoException.CannotUndo;

    protected override void PrepareRedoInternal(Document doc, IDocumentObject obj) => _ = Inner.PrepareRedo(doc) ? unit : throw UndoException.CannotRedo;

    protected override void PerformRedoInternal(Document doc, IDocumentObject obj) => _ = Inner.PerformRedo(doc) ? unit : throw UndoException.CannotRedo;
}
