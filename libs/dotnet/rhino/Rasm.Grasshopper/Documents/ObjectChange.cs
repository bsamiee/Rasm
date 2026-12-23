using System.Linq.Expressions;
using System.Reflection;
using Eto.Drawing;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Colour;
using Grasshopper2.UI.Icon;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum IsolatedWires { None = 0, Pins = 1, Inputs = 1 << 1, Outputs = 1 << 2 }

public closed record ObjectChange {
    public sealed record Removed : ObjectChange {
        public Seq<WireEnds> Wires { get; init; }
    }

    public sealed record Cleared : ObjectChange;

    public sealed record Activity(ObjectActivity Value) : ObjectChange;

    public sealed record Display(ObjectDisplay Value) : ObjectChange;

    public sealed record Toggled : ObjectChange;

    public sealed record Isolated(IsolatedWires Connections) : ObjectChange;

    public sealed record Coloured(Option<Colour> Value) : ObjectChange;

    public sealed record Named(string Name) : ObjectChange;

    public sealed record Iconed(IIcon Icon) : ObjectChange;

    public sealed record Moved(SizeF By) : ObjectChange;

    public sealed record Resized(SizeF To) : ObjectChange;

    public sealed record Modified(Func<Modifiers, Modifiers> Change) : ObjectChange;

    public sealed record Expressed(Option<string> Expression) : ObjectChange;

    public sealed record Pinned(Guid Pin, Option<int> Index = default) : ObjectChange;

    public sealed record Unpinned(Guid Pin) : ObjectChange;

    public sealed record Stored(string Key, Action<KeyedValues> Write) : ObjectChange {
        public Effects Response { get; init; } = Effects.ExpireSolution;
        public Guid Gesture { get; init; } = Guid.NewGuid();

        public IO<Unit> Commit(IDocumentObject owner, VerbNoun name)
            => IO.lift(() => owner.Document is { } document
                ? DocumentEdit.Apply(document, name, () => DocumentEdit.Member(document, owner).Map(_ => Seq<DocumentEdit>(At(owner)))).Map(unit)
                : IO.lift(() => Write(owner.CustomValues))).Flatten().OnMainThread;
    }

    public sealed record Set : ObjectChange {
        internal Fin<(Type Owner, PropertyInfo Property, Action<IDocumentObject> Assign)> Binding { get; }
        public Effects Response { get; init; } = Effects.ExpireSolution;
        public bool AutoExtend { get; init; } = true;

        internal Set(Fin<(Type Owner, PropertyInfo Property, Action<IDocumentObject> Assign)> binding) => Binding = binding;
    }

    public sealed record Grouped(string Name, Option<OpenColor.Family> Colour) : ObjectChange;

    public sealed record Clustered : ObjectChange;

    public sealed record Chained : ObjectChange;

    private const IsolatedWires AllIsolated = IsolatedWires.Pins | IsolatedWires.Inputs | IsolatedWires.Outputs;

    public DocumentEdit.Change At(IDocumentObject owner) => new(new ObjectQuery.Ids(owner.InstanceId), this);

    public static Set Setting<TObject, T>(Expression<Func<TObject, T>> property, T value) where TObject : IDocumentObject
        => new(property.Body is MemberExpression { Expression: ParameterExpression receiver, Member: PropertyInfo { CanRead: true, CanWrite: true } member }
            && receiver == property.Parameters[0]
            ? Fin.Succ((typeof(TObject), member, (Action<IDocumentObject>)(owner => member.SetValue(owner, value))))
            : Fault.Of(RhinoReason.Unsupported, property));

    internal Fin<Unit> Apply(Document document, Seq<IDocumentObject> objects, ActionList actions) {
        Fin<Unit> Each(Func<IDocumentObject, Fin<Unit>> change) => objects.FoldM(unit, (_, item) => change(item)).As();

        Fin<Unit> Record(System.Action change, params Seq<Grasshopper2.Undo.Action> undo) {
            undo.Iter(actions.Add);
            change();
            return unit;
        }

        DocumentMethods methods = document.Methods;
        return this switch {
            Removed { Wires: var wires } =>
                from primary in Fault.Unless(objects.ForAll(member => ReferenceEquals(member.FoundingObject, member)
                    && document.Objects.Contains(member.InstanceId, ObjectLevel.Primary)), RhinoReason.Invalid, objects)
                let removed = toHashSet(objects.Map(static member => member.InstanceId))
                from linked in wires.Distinct().Traverse(wire => WireGraph.Endpoints(document, wire)
                    .Filter(static pair => WireData.TryCreate(pair.Source, pair.Target, out _))
                    .ToFin(Fault.Of(RhinoReason.Missing, wire))
                    .Map(pair => Conversions.Present(!removed.Contains(pair.Source.FoundingObject.InstanceId)
                        && !removed.Contains(pair.Target.FoundingObject.InstanceId), wire))).As()
                let cuts = linked.Somes().Strict()
                from deleted in Fault.Unless(methods.DeleteObjects([.. objects], [.. cuts], actions) == objects.Count + cuts.Count
                    && objects.ForAll(member => !document.Objects.Contains(member.InstanceId, ObjectLevel.Primary)), RhinoReason.Declined, objects)
                select unit,
            Cleared => ignore(methods.DeleteObjectData([.. objects], actions)),
            Activity { Value: var activity } => Conversions.Known(activity).Map(known => known switch {
                ObjectActivity.Enabled => ignore(methods.EnableObjects([.. objects], actions)),
                ObjectActivity.Disabled => ignore(methods.DisableObjects([.. objects], actions)),
            }),
            Display { Value: var display } => Conversions.Known(display).Map(known => known switch {
                ObjectDisplay.Visible => ignore(methods.ShowObjects([.. objects], actions)),
                ObjectDisplay.Hidden => ignore(methods.HideObjects([.. objects], actions)),
            }),
            Toggled => ignore(methods.ToggleDisplayObjects([.. objects], actions)),
            Isolated { Connections: var links } => Fault.Unless((links & ~AllIsolated) is IsolatedWires.None, RhinoReason.Unsupported, links)
                .Map(_ => Isolate(objects, links, actions)),
            Coloured { Value: var colour } => ignore(methods.SetColourOverrideObjects([.. objects], colour.ValueUnsafe(), actions)),
            Grouped { Name: var name, Colour: var colour } => colour.Traverse(Conversions.Known).As()
                .Bind(valid => Conversions.Required(methods.GroupObjects([.. objects], name, valid.ToNullable(), actions), subject: name).Map(static _ => unit)),
            Clustered => methods.CanCreateCluster(objects, out string whyNot)
                ? Conversions.Required(methods.ClusterObjects([.. objects], actions), subject: objects).Map(static _ => unit)
                : Fault.Of(RhinoReason.Declined, whyNot),
            Chained => methods.CanCreateChain(objects, out string whyNot)
                ? Conversions.Required(methods.ChainObjects([.. objects], actions), subject: objects).Map(static _ => unit)
                : Fault.Of(RhinoReason.Declined, whyNot),
            Named { Name: var name } => Each(member => string.Equals(member.UserName, name, StringComparison.Ordinal)
                ? unit
                : Record(() => member.UserName = name, new RenameAction(member))),
            Iconed { Icon: var icon } => Each(member => Record(() => member.ModifyIcon(icon), new ModifyIconAction(member))),
            Moved { By: var offset } =>
                from valid in Fault.Unless(float.IsFinite(offset.Width) && float.IsFinite(offset.Height), RhinoReason.Invalid, offset)
                from moved in offset.Width is 0f && offset.Height is 0f ? unit :
                Each(member => Conversions.Required(member.Attributes, subject: member.InstanceId)
                    .Bind(attributes => Record(() => attributes.Move(offset.Width, offset.Height), new PivotAction(member))))
                select unit,
            Resized { To: var size } =>
                from valid in Fault.Unless(float.IsFinite(size.Width) && float.IsFinite(size.Height) && size.Width >= 0f && size.Height >= 0f,
                    RhinoReason.Invalid, size)
                from resized in Each(member => Conversions.Cast<IResizableAttributes>(member.Attributes, member.InstanceId)
                    .Bind(resizable => resizable.Size.Equals(size) ? unit : Record(() => resizable.Size = size, new ResizeAction(member))))
                select unit,
            Modified { Change: var modified } => Each(member => Conversions.Cast<IParameter>(member, member.InstanceId)
                .Bind(parameter => Record(() => parameter.Modifiers = modified(parameter.Modifiers), new ParameterModifierAction(parameter)))),
            Expressed { Expression: var expression } => Each(member => Conversions.Cast<AbstractParameter>(member, member.InstanceId)
                .Bind(parameter => Record(
                    () => (parameter.ExpressionText, parameter.ExpressionEnabled) = (expression.ValueUnsafe(), expression.IsSome),
                    new ExpressionTextAction(parameter),
                    new ExpressionEnabledAction(parameter)))),
            Pinned { Pin: var id, Index: var index } => Conversions.Cast<IPin>(document.Objects.Find(id), id).Bind(pin => Each(member =>
                member is IPinCushion cushion && Pins.CanBeAttachedTo(pin, member)
                    ? Fault.Unless(Pins.Pin(pin, member, index.IfNone(cushion.Pins.AboveCount), actions) || Pins.BothAgree(pin, member),
                        RhinoReason.Declined, (member.InstanceId, id))
                    : Fault.Of(RhinoReason.Mismatched, (member.InstanceId, id)))),
            Unpinned { Pin: var id } => Conversions.Cast<IPin>(document.Objects.Find(id), id).Bind(pin => Each(member =>
                Pins.BothAgree(pin, member)
                    ? Fault.Unless(Pins.Unpin(pin, actions), RhinoReason.Declined, (member.InstanceId, id))
                    : Fault.Of(RhinoReason.Mismatched, (member.InstanceId, id)))),
            Stored stored => Each(member => Record(() => stored.Write(member.CustomValues),
                new GestureAction(new CustomValueAction(member, stored.Key, stored.Response), stored.Gesture))),
            Set set => set.Binding.Bind(binding => Each(member => binding.Owner.IsInstanceOfType(member)
                ? Record(() => binding.Assign(member), new PropertyAction(member, binding.Property.Name, set.Response, set.AutoExtend))
                : Fault.Of(RhinoReason.Mismatched, (member.InstanceId, binding.Owner)))),
        };
    }

    private static Unit Isolate(Seq<IDocumentObject> objects, IsolatedWires links, ActionList actions) {
        Seq<IDocumentObject> members = objects + Reachability.From(objects, static current => current.Bind(static member => toSeq(member.ChildrenObjects))).Strict();
        System.Collections.Generic.HashSet<Guid> omit = [.. members.Map(static member => member.InstanceId)];
        Seq<IParameter> parameters = links.HasFlag(IsolatedWires.Inputs) || links.HasFlag(IsolatedWires.Outputs)
            ? members.Choose(static member => Optional(member as IParameter)).Strict()
            : [];
        return (links.HasFlag(IsolatedWires.Pins)
            ? toSeq((members.Choose(static member => Optional(member as IPinCushion)).Bind(static cushion => toSeq(cushion.Pins.AboveAndBelow))
                    .Filter(pin => !omit.Contains(pin.InstanceId))
                + members.Choose(static member => Optional(member as IPin))
                    .Filter(pin => pin.PinningTarget != Guid.Empty && !omit.Contains(pin.PinningTarget)))
                .DistinctBy(static pin => pin.InstanceId)).Strict()
            : []).Iter(pin => ignore(Pins.Unpin(pin, actions)))
            .Return(links.HasFlag(IsolatedWires.Inputs) ? parameters : []).Iter(target => ignore(Connections.DisconnectAllInputsExcept(target, omit, actions)))
            .Return(links.HasFlag(IsolatedWires.Outputs) ? parameters : []).Iter(source => ignore(Connections.DisconnectAllOutputsExcept(source, omit, actions)));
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
