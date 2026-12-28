using System.ComponentModel;
using System.Linq.Expressions;
using System.Numerics.Tensors;
using System.Reflection;
using System.Runtime.CompilerServices;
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
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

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
    private readonly Func<Document, ActionList, IO<Option<HashMap<Guid, Guid>>>> _perform;

    private DocumentEdit(Func<Document, ActionList, IO<Option<HashMap<Guid, Guid>>>> perform) => _perform = perform;

    internal IO<Option<HashMap<Guid, Guid>>> Perform(Document document, ActionList actions) => _perform(document, actions);

    public static DocumentEdit Of(Func<Document, ActionList, IO<Unit>> perform)
        => new((document, actions) => perform(document, actions).Map(static _ => Option<HashMap<Guid, Guid>>.None));

    public static DocumentEdit Expect(Guid hash)
        => Acting((document, _) => Fault.Unless(document.Hash == hash, RhinoReason.Mismatched, (document.Identity, hash)));

    // --- [OBJECTS]

    public static DocumentEdit Place(ObjectSource source, PointF at)
        => Acting((document, actions) => source.Instance.Bind(target => Placed(document, target, at, actions)));

    public static DocumentEdit Merge(DefinitionSource source, PointF at, PasteBehaviour connections = default)
        => new((document, actions) => IO.lift(() => Located(at)).Bind(_ => Merged(document, source, at, connections, actions)).Map(static mapping => Some(mapping)));

    public static DocumentEdit Delete(ObjectQuery objects)
        => Over(objects, static (document, found, actions) => Fault.Unless(found.ForAll(member => ReferenceEquals(member.FoundingObject, member)
                && document.Objects.Contains(member.InstanceId, ObjectLevel.Primary)), RhinoReason.Invalid, found)
            .Bind(_ => Fault.Unless(document.Methods.DeleteObjects([.. found], wires: null, actions) == found.Count
                && found.ForAll(member => !document.Objects.Contains(member.InstanceId, ObjectLevel.Primary)), RhinoReason.Declined, found)));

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
        ObjectQuery objects, string key, Action<KeyedValues> write, Effects response = Effects.ExpireSolution, Guid gesture = default) {
        Guid extending = Gesture(gesture);
        return Each(objects, (member, actions) => Recorded(actions, () => write(member.CustomValues),
            new GestureAction(new CustomValueAction(member, key, response), extending)));
    }

    public static Fin<DocumentEdit> SetValue<T>(ObjectQuery objects, StoredValueKey<T> key, T value, Guid gesture = default) where T : notnull
        => key.Print(value).Map(text => SetCustomValue(objects, key.Name, values => values.Set(key.Name, text), gesture: gesture));

    // --- [ARRANGEMENT]

    public static DocumentEdit Move(ObjectQuery objects, SizeF by)
        => Over(objects, (document, found, actions) => Fault.Unless(float.IsFinite(by.Width) && float.IsFinite(by.Height), RhinoReason.Invalid, by)
            .Map(_ => Landed(by == SizeF.Empty ? [] : ObjectPlacement.Movable(document, found).Map(member => (member, member.Attributes.Pivot + by)), actions)));

    public static DocumentEdit Resize(ObjectQuery objects, SizeF to)
        => Over(objects, (_, found, actions) => Fault.Unless(
                to is { Width: >= 0f and < float.PositiveInfinity, Height: >= 0f and < float.PositiveInfinity }, RhinoReason.Invalid, to)
            .Bind(_ => found.FoldM(unit, (_, member) => Conversions.Cast<IResizableAttributes>(member.Attributes, member.InstanceId)
                .Bind(resizable => resizable.Size.Equals(to) ? unit : Recorded(actions, () => resizable.Size = to, new ResizeAction(member)))).As()));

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
        => Over(objects, static (document, found, actions) => document.Methods.CanCreateChain(found, out string whyNot)
            ? Conversions.Required(document.Methods.ChainObjects([.. found], actions), subject: found).Map(static _ => unit)
            : Fault.Of(RhinoReason.Declined, whyNot));

    public static DocumentEdit Pin(IPin pin, IDocumentObject to, Option<int> at = default)
        => Acting((document, actions) =>
            from attached in Conversions.Cast<IPin>(document.Objects.Find(pin.InstanceId), pin.InstanceId)
            from located in Member(document, to)
            from cushion in Conversions.Cast<IPinCushion>(to, to.InstanceId)
            from fits in Fault.Unless(Pins.CanBeAttachedTo(attached, to), RhinoReason.Mismatched, (to.InstanceId, pin.InstanceId))
            from pinned in Fault.Unless(Pins.Pin(attached, to, at.IfNone(cushion.Pins.AboveCount), actions) || Pins.BothAgree(attached, to),
                RhinoReason.Declined, (to.InstanceId, pin.InstanceId))
            select unit);

    public static DocumentEdit Unpin(IPin pin)
        => Acting((document, actions) => Conversions.Cast<IPin>(document.Objects.Find(pin.InstanceId), pin.InstanceId)
            .Bind(attached => Fault.Unless(Pins.Unpin(attached, actions), RhinoReason.Declined, pin.InstanceId)));

    // --- [DATA]

    public static DocumentEdit SetData(IParameter parameter, ITree data, Option<ITree> expected = default, Guid gesture = default) {
        Guid extending = Gesture(gesture);
        return Acting((document, actions) => Assigned(document, parameter, data, expected, extending, actions));
    }

    public static DocumentEdit SetData<T>(IParameter<T> parameter, Func<Tree<T>, Fin<Tree<T>>> change, Guid gesture = default) where T : notnull {
        Guid extending = Gesture(gesture);
        return Acting((document, actions) =>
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

    public static DocumentEdit SetExpression(ObjectQuery objects, Option<string> expression)
        => Each(objects, (member, actions) => Conversions.Cast<AbstractParameter>(member, member.InstanceId)
            .Bind(parameter => Recorded(actions,
                () => (parameter.ExpressionText, parameter.ExpressionEnabled) = (expression.ValueUnsafe(), expression.IsSome),
                new ExpressionTextAction(parameter), new ExpressionEnabledAction(parameter))));

    // --- [PARAMETERS]

    public static DocumentEdit AddParameter(Component component, IParameter parameter, Side side, int at)
        => Sided(component, side, (known, actions) => Fault.Unless(!component.Document.Objects.Contains(parameter.InstanceId, ObjectLevel.Both),
            RhinoReason.Repeated, parameter.InstanceId).Map(_ => {
                Action<IParameter, int, ActionList> insert = known is Side.Input ? component.Parameters.AddInput : component.Parameters.AddOutput;
                insert(parameter, at, actions);
                return unit;
            }));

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
            from linked in Linked(source, target, atSource, atTarget, actions)
            select unit);

    public static DocumentEdit Disconnect(params Seq<WireEnds> wires)
        => Acting((document, actions) => wires.Distinct().FoldM(unit, (_, ends) => Existing(document, ends).Bind(held => Cut(document, held.Wire, actions))).As());

    public static DocumentEdit Isolate(ObjectQuery objects, bool pins, bool inputs, bool outputs)
        => Over(objects, (_, found, actions) => {
            Seq<IDocumentObject> members = found + Reachability.From(found, static current => current.Bind(static member => toSeq(member.ChildrenObjects))).Strict();
            System.Collections.Generic.HashSet<Guid> omit = [.. members.Map(static member => member.InstanceId)];
            Seq<IParameter> parameters = members.Choose(static member => Optional(member as IParameter)).Strict();
            return (pins
                ? toSeq((members.Choose(static member => Optional(member as IPinCushion)).Bind(static cushion => toSeq(cushion.Pins.AboveAndBelow))
                        .Filter(pin => !omit.Contains(pin.InstanceId))
                    + members.Choose(static member => Optional(member as IPin))
                        .Filter(pin => pin.PinningTarget != Guid.Empty && !omit.Contains(pin.PinningTarget)))
                    .DistinctBy(static pin => pin.InstanceId)).Strict()
                : []).Iter(pin => ignore(Pins.Unpin(pin, actions)))
                .Return(inputs ? parameters : []).Iter(target => ignore(Connections.DisconnectAllInputsExcept(target, omit, actions)))
                .Return(outputs ? parameters : []).Iter(source => ignore(Connections.DisconnectAllOutputsExcept(source, omit, actions)));
        });

    public static DocumentEdit Insert(IParameter inserted, WireEnds wire, Option<PointF> at = default)
        => Acting((document, actions) =>
            from held in Existing(document, wire)
            from free in Unwired(inserted)
            from position in at.Match(Some: static point => Fin.Succ(point), None: () => Midpoint(held.Source, held.Target))
            from placed in Placed(document, inserted, position, actions)
            from removed in Cut(document, held.Wire, actions)
            from first in Linked(held.Source, inserted, held.Wire.SourceIndex, 0, actions)
            from second in Linked(inserted, held.Target, 0, held.Wire.TargetIndex, actions)
            select unit);

    public static DocumentEdit Insert(IParameter inserted, IParameter beside, Side side)
        => Acting((document, actions) =>
            from known in Conversions.Known(side)
            from located in Member(document, beside)
            from ends in Conversions.Required(beside.Attributes as IParameterAttributes, subject: beside.Nomen.Name)
            from free in Unwired(inserted)
            from placed in Placed(document, inserted, Beside(inserted, ends, known), actions)
            from moved in Transferred(document, beside, inserted, known, actions)
            let pair = known is Side.Input ? (Source: inserted, Target: beside) : (Source: beside, Target: inserted)
            from linked in Fault.Unless(Connections.Connect(pair.Source, pair.Target, actions), RhinoReason.Declined, (pair.Source.InstanceId, pair.Target.InstanceId))
            select unit);

    public static DocumentEdit Splice(IParameter middle)
        => Acting((document, actions) =>
            from located in Floating(document, middle)
            from sources in WireGraph.Ends(document, middle.Inputs).Traverse(source => Existing(document, new WireEnds(source.InstanceId, middle.InstanceId)).Map(_ => source)).As()
            from targets in WireGraph.Ends(document, middle.Outputs).Traverse(target => Existing(document, new WireEnds(middle.InstanceId, target.InstanceId)).Map(_ => target)).As()
            let sourceIds = toHashSet(sources.Map(static source => source.InstanceId))
            from paired in Fault.Unless(sources.Count > 0 && sources.Count == middle.Inputs.Count && targets.Count > 0
                && targets.Count == middle.Outputs.Count && !targets.Exists(target => sourceIds.Contains(target.InstanceId)),
                RhinoReason.Invalid, middle.InstanceId)
            from wired in (sources.Count, targets.Count) switch {
                (1, 1) when sources[0].Outputs.IndexOf(targets[0].InstanceId) < 0 =>
                    Fault.Unless(Connections.CutOutMiddleMan(sources[0], middle, targets[0], actions), RhinoReason.Declined, middle.InstanceId),
                _ => (from right in targets from left in sources select (Left: left, Right: right))
                    .FoldM(unit, (_, pair) => Linked(pair.Left, pair.Right,
                        pair.Left.Outputs.IndexOf(pair.Right.InstanceId) >= 0 ? int.MaxValue : pair.Left.Outputs.IndexOf(middle.InstanceId),
                        pair.Right.Inputs.IndexOf(pair.Left.InstanceId) >= 0 ? int.MaxValue : pair.Right.Inputs.IndexOf(middle.InstanceId), actions)).As(),
            }
            from deleted in Dropped(document, middle, actions)
            select unit);

    public static DocumentEdit Retype(IParameter relay, StateAspects aspects = StateAspects.Revertable)
        => Acting((document, actions) =>
            from located in Floating(document, relay)
            let sources = WireGraph.Ends(document, relay.Inputs)
            from typed in Conversions.Required(ObjectProxies.CreateOverlappingParameter(sources.IsEmpty ? WireGraph.Ends(document, relay.Outputs) : sources), subject: relay.InstanceId)
            from copied in Try.lift(() => {
                typed.UserName = relay.UserName;
                AbstractParameter.SiphonProperties(relay, typed, aspects);
                return unit;
            }).Run()
            from placed in Placed(document, typed, relay.Attributes.Bounds.Center, actions)
            from migrated in Transferred(document, relay, typed, Side.Input, actions)
            from forwarded in Transferred(document, relay, typed, Side.Output, actions)
            from deleted in Dropped(document, relay, actions)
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
        change();
        return unit;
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
           from number in pear.Converted<double>(slider.InstanceId)
           from finite in Fault.Unless(double.IsFinite(number.Item), RhinoReason.Invalid, number.Item)
           from moved in Recorded(actions, () => slider.InternalSlider.SetLimits(slider.InternalNumber.WithValue(decimal.CreateSaturating(number.Item))),
               new GestureAction((ObjectAction)Restoring(slider), gesture))
           select unit;

    [Description("Puts the number of a slider back through its grip. The grip keeps the number and writes the data, so data alone would leave the grip behind")]
    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    [return: UnsafeAccessorType("Grasshopper2.Parameters.Special.NumberSliderObject+SliderNumberUndoAction, Grasshopper2")]
    private static extern object Restoring(NumberSliderObject slider);

    // --- [PLACING]

    internal static Fin<Unit> Member(Document document, IDocumentObject member)
        => Fault.Unless(member.Document == document && (ReferenceEquals(document.Objects.Find(member.InstanceId), member)
                || (member is IPin pin && document.Objects.Pins.Any(held => ReferenceEquals(held, pin)))),
            RhinoReason.Invalid, (document.Identity, member.InstanceId, member.Document?.Identity));

    internal static IO<T> Added<T>(Document document, T target) where T : IDocumentObject
        => IO.lift(() => Fault.Unless(document.Objects.Add(target), RhinoReason.Declined, target.Nomen.Name).Map(_ => target))
            | @catch(static error => error.HasException<LoggedException>(), error => IO.fail<T>(Fault.Of(RhinoReason.Declined, target.Nomen.Name, inner: error)));

    private static Fin<Unit> Located(PointF at) => Fault.Unless(float.IsFinite(at.X) && float.IsFinite(at.Y), RhinoReason.Invalid, at);

    private static Fin<Unit> Placed(Document document, IDocumentObject member, PointF at, ActionList actions) {
        Fin<Unit> PlaceAt(IDocumentObject target, PointF point) {
            CreateObjectAction undo = new(GrasshopperIO.IO.GetIoId(target.GetType()), target.InstanceId, point);
            Fin<bool> added = Try.lift(() => document.Objects.Add(target, point)).Run();
            _ = Optional(document.Objects.Find(target.InstanceId)).Filter(item => ReferenceEquals(item, target)).Iter(_ => actions.Add(undo));
            return added.Bind(success => Fault.Unless(success, RhinoReason.Declined, target.Nomen.Name)).Map(_ => {
                target.SetCreationInfo();
                return unit;
            });
        }

        Fin<Unit> Paired(JumpObject jump) {
            jump.Attributes.Layout(Shape.Default);
            float offset = (jump.Attributes.Bounds.Width + SnappingSettings.Current.HorizontalGapSize) / 2f;
            JumpObject twin = new() { Colour = jump.Colour, Family = Guid.NewGuid(), Order = 1 };
            (jump.Family, jump.Order) = (twin.Family, 0);
            return PlaceAt(jump, at.Move(-offset, 0f)).Bind(_ => PlaceAt(twin, at.Move(offset, 0f)));
        }

        return Located(at).Bind(_ => Try.lift(() => member switch {
            _ when member.Document is not null || member.ParentObject is not null => Fault.Of(RhinoReason.Declined, member.InstanceId),
            _ when member.EntireFamily.Any(item => document.Objects.Contains(item.InstanceId, ObjectLevel.Both))
                => Fault.Of(RhinoReason.Repeated, member.InstanceId),
            JumpObject jump when jump.Family == Guid.Empty => Paired(jump),
            _ => PlaceAt(member, at),
        }).Run()).MapFail(error => error.HasException<LoggedException>() ? Fault.Of(RhinoReason.Declined, member.Nomen.Name, inner: error) : error);
    }

    private static IO<HashMap<Guid, Guid>> Merged(Document document, DefinitionSource content, PointF point, PasteBehaviour connections, ActionList actions)
        => Document.Open(content).Bind(merged => IO.lift(() => {
            ObjectList source = merged.Objects;
            int count = source.Count;
            HashMap<Guid, Guid> mapping = toHashMap(source.ChangeAllIds().Select(static pair => (pair.Key, pair.Value)));
            toSeq(source.Forwards).Iter(static member => {
                member.SetCreationInfo();
                member.Attributes.Layout(Shape.Default);
            });
            PointF offset = point - source.AttributeBounds.Center;
            toSeq(source.Attributes).Iter(attributes => attributes.Move(offset.X, offset.Y));
            return Fault.Unless(count > 0 && document.Objects.Absorb(source, connections.HasFlag(PasteBehaviour.ReinstateInputs),
                connections.HasFlag(PasteBehaviour.ReinstateOutputs), actions) == count, RhinoReason.Declined, (document.Identity, count)).Map(_ => mapping);
        }).OnMainThread).Bracket();

    private static PointF Beside(IParameter added, IParameterAttributes ends, Side side) {
        added.Attributes.Layout(Shape.Default);
        SizeF offset = new(SnappingSettings.Current.HorizontalGapSize + added.Attributes.Bounds.Width / 2f, 0f);
        return side is Side.Input ? ends.Inlet - offset : ends.Outlet + offset;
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
            .Bind(pair => Conversions.Present(WireData.TryCreate(pair.Source, pair.Target, out WireData wire), (pair.Source, pair.Target, Wire: wire)))
            .ToFin(Fault.Of(RhinoReason.Missing, ends));

    private static Fin<Unit> Cut(Document document, WireData wire, ActionList actions) => Fault.Unless(wire.TryDisconnect(document, actions), RhinoReason.Declined, wire);

    private static Fin<Unit> Dropped(Document document, IParameter parameter, ActionList actions)
        => Fault.Unless(document.Methods.DeleteObjects([parameter], wires: null, actions) is 1, RhinoReason.Declined, parameter.InstanceId);

    private static Fin<Unit> Floating(Document document, IParameter parameter)
        => Member(document, parameter).Bind(_ => Fault.Unless(parameter.Kind is Kind.Floating, RhinoReason.Invalid, (parameter.InstanceId, parameter.Kind)));

    private static Fin<Unit> Unwired(IParameter parameter)
        => Fault.Unless(parameter.Document is null && parameter.ParentObject is null && parameter.Kind is Kind.Floating
            && parameter.Inputs.Count is 0 && parameter.Outputs.Count is 0, RhinoReason.Invalid, parameter.InstanceId);

    private static Fin<Unit> Linked(IParameter source, IParameter target, int atSource, int atTarget, ActionList actions) {
        static int Position(int requested, int current, int count)
            => (requested, current) switch {
                (int.MaxValue, >= 0) => current,
                (_, >= 0) => int.Clamp(requested, 0, count - 1),
                _ => int.Clamp(requested, 0, count),
            };

        int output = source.Outputs.IndexOf(target.InstanceId);
        int input = target.Inputs.IndexOf(source.InstanceId);
        int left = Position(atSource, output, source.Outputs.Count);
        int right = Position(atTarget, input, target.Inputs.Count);
        bool connected = output >= 0;
        return (connected, input >= 0) switch {
            (true, true) when output == left && input == right => unit,
            (true, false) or (false, true) => Fault.Of(RhinoReason.Invalid, (source.InstanceId, target.InstanceId, output, input)),
            _ => Fault.Unless((!connected || Connections.Disconnect(source, target, actions))
                && Connections.Connect(source, target, left, right, actions), RhinoReason.Declined, (source.InstanceId, target.InstanceId)),
        };
    }

    private static Fin<Unit> Transferred(Document document, IParameter original, IParameter replacement, Side side, ActionList actions)
        => toSeq((side is Side.Input ? original.Inputs : original.Outputs).Forwards).Strict()
            .Traverse(id => Conversions.Required(document.Objects.FindParameter(id), subject: id).Bind(other =>
                Existing(document, side is Side.Input ? new WireEnds(id, original.InstanceId) : new WireEnds(original.InstanceId, id)).Map(_ => other))).As()
            .Bind(peers => peers.FoldM(unit, (_, peer) => Fault.Unless(side is Side.Input
                ? Connections.ReplaceTarget(peer, original, replacement, actions)
                : Connections.ReplaceSource(original, replacement, peer, actions), RhinoReason.Declined, (original.InstanceId, peer.InstanceId))).As());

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

    internal GestureAction(ObjectAction inner, Guid gesture) : base(inner.Id, inner.Response) => (Inner, Gesture) = (inner, gesture);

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
