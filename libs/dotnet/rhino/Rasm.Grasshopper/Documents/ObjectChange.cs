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
using Rasm.Traversals;

namespace Rasm.Grasshopper.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ObjectChange {
    public sealed record Removed(bool DataOnly = false) : ObjectChange;

    public sealed record Enabled(bool Value) : ObjectChange;

    public sealed record Shown(bool Value) : ObjectChange;

    public sealed record Isolated(bool Pins, bool Inputs, bool Outputs) : ObjectChange;

    public sealed record Coloured(Option<Colour> Value) : ObjectChange;

    public sealed record Named(string Name) : ObjectChange;

    public sealed record Iconed(IIcon Icon) : ObjectChange;

    public sealed record Moved(SizeF By) : ObjectChange;

    public sealed record Resized(SizeF To) : ObjectChange;

    public sealed record Modified(Func<Modifiers, Modifiers> Change) : ObjectChange;

    public sealed record Expressed(Option<string> Expression) : ObjectChange;

    public sealed record Pinned(Guid Pin, bool Attached = true) : ObjectChange;

    public sealed record Stored(string Key, Action<KeyedValues> Write) : ObjectChange {
        public Effects Response { get; init; } = Effects.ExpireSolution;
        public Guid Gesture { get; init; } = Guid.NewGuid();
    }

    public sealed record Set(LambdaExpression Property, object? Value) : ObjectChange {
        public Effects Response { get; init; } = Effects.ExpireSolution;
    }

    public sealed record Grouped(string Name, Option<OpenColor.Family> Colour) : ObjectChange;

    public sealed record Clustered : ObjectChange;

    public sealed record Chained : ObjectChange;

    // --- [FACTORIES]

    public static ObjectChange Setting<TObject, T>(Expression<Func<TObject, T>> property, T value) where TObject : IDocumentObject => new Set(property, value);

    // --- [ROUTES]

    internal IO<Unit> Applied(Document document, Seq<IDocumentObject> objects, ActionList actions)
        => this switch {
            Removed { DataOnly: true } => IO.lift(() => ignore(document.Methods.DeleteObjectData([.. objects], actions))),
            Removed => IO.lift(() => ignore(document.Methods.DeleteObjects([.. objects], wires: null, actions))),
            Enabled { Value: true } => IO.lift(() => ignore(document.Methods.EnableObjects([.. objects], actions))),
            Enabled => IO.lift(() => ignore(document.Methods.DisableObjects([.. objects], actions))),
            Shown { Value: true } => IO.lift(() => ignore(document.Methods.ShowObjects([.. objects], actions))),
            Shown => IO.lift(() => ignore(document.Methods.HideObjects([.. objects], actions))),
            Isolated { Pins: var pins, Inputs: var inputs, Outputs: var outputs } =>
                from omit in IO.lift(() => new System.Collections.Generic.HashSet<Guid>(objects.Map(static member => member.InstanceId)))
                from isolated in IO.lift(() => objects.Iter(member => document.Methods.IsolateObject(member, pins, inputs, outputs, omit, actions)))
                select unit,
            Coloured { Value: var colour } => IO.lift(() => ignore(document.Methods.SetColourOverrideObjects([.. objects], colour.ValueUnsafe(), actions))),
            Grouped { Name: var name, Colour: var colour } => IO.lift(() => Conversions.Required(document.Methods.GroupObjects([.. objects], name, colour.ToNullable(), actions)).Map(static _ => unit)),
            Clustered => IO.lift(() => document.Methods.CanCreateCluster(objects, out string whyNot)
                ? Conversions.Required(document.Methods.ClusterObjects([.. objects], actions)).Map(static _ => unit)
                : Fault.Of(RhinoReason.Declined, whyNot)),
            Chained => IO.lift(() => document.Methods.CanCreateChain(objects, out string whyNot)
                ? Conversions.Required(document.Methods.ChainObjects([.. objects], actions)).Map(static _ => unit)
                : Fault.Of(RhinoReason.Declined, whyNot)),
            Named { Name: var name } => Each(objects, member => Recorded(actions, () => member.UserName = name, new RenameAction(member))),
            Iconed { Icon: var icon } => Each(objects, member => Recorded(actions, () => member.ModifyIcon(icon, overrideExtrinsicIcon: true), new ModifyIconAction(member))),
            Moved { By: var by } => Each(objects, member => Recorded(actions, () => member.Attributes.Pivot += by, new PivotAction(member))),
            Resized { To: var size } => Each(objects, member => member.Attributes switch {
                IResizableAttributes resizable => Recorded(actions, () => resizable.Size = size, new ResizeAction(member)),
                _ => Fault.Of(RhinoReason.Mismatched, member.Nomen.Name),
            }),
            Modified { Change: var modified } => Each(objects, member => member switch {
                IParameter parameter => Recorded(actions, () => parameter.Modifiers = modified(parameter.Modifiers), new ParameterModifierAction(parameter)),
                _ => Fault.Of(RhinoReason.Mismatched, member.Nomen.Name),
            }),
            Expressed { Expression: var expression } => Each(objects, member => member switch {
                AbstractParameter parameter => Recorded(
                    actions,
                    () => (parameter.ExpressionText, parameter.ExpressionEnabled) = (expression.ValueUnsafe(), expression.IsSome),
                    new ExpressionTextAction(parameter),
                    new ExpressionEnabledAction(parameter)),
                _ => Fault.Of(RhinoReason.Mismatched, member.Nomen.Name),
            }),
            Pinned { Pin: var id, Attached: var attached } => Each(objects, member => (member, document.Objects.Find(id), attached) switch {
                (IPinCushion cushion, IPin pin, true) when Pins.CanBeAttachedTo(pin, member) => ignore(Pins.Pin(pin, member, cushion.Pins.AboveCount, actions)),
                (IPinCushion, IPin pin, false) when pin.PinningTarget == member.InstanceId => ignore(Pins.Unpin(pin, actions)),
                _ => Fault.Of(RhinoReason.Mismatched, (member.Nomen.Name, id)),
            }),
            Stored { Key: var key, Write: var write } stored => Each(objects, member => Recorded(actions, () => write(member.CustomValues), new GestureAction(new CustomValueAction(member, key, stored.Response), stored.Gesture))),
            Set { Property: { Body: MemberExpression { Member: PropertyInfo property } } lambda, Value: var value } set => Each(objects, member =>
                lambda.Parameters is [{ Type: var owner }] && owner.IsInstanceOfType(member)
                    ? Recorded(actions, () => property.SetValue(member, value), new PropertyAction(member, property.Name, set.Response, autoExtend: true))
                    : Fault.Of(RhinoReason.Mismatched, (member.Nomen.Name, owner: lambda.Parameters[0].Type))),
            Set { Property: var lambda } => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, lambda)),
        };

    private static IO<Unit> Each(Seq<IDocumentObject> objects, Func<IDocumentObject, Fin<Unit>> step) => IO.lift(() => objects.MapM(step)).Map(static _ => unit);

    private static Fin<Unit> Recorded(ActionList actions, System.Action change, params Seq<Grasshopper2.Undo.Action> undo) => undo.Iter(actions.Add).Return(fun(change)());
}

// --- [SERVICES] ------------------------------------------------------------------------

[GrasshopperIO.IoId("4f0c5d63-9b1e-4f43-8d0e-2a7c6b5e91d4")]
internal sealed class GestureAction : ObjectAction {
    internal GestureAction(ObjectAction inner, Guid gesture) : base(inner.Id, inner.Response) => (Inner, Gesture) = (inner, gesture);

    public GestureAction(GrasshopperIO.IReader reader) : base(reader) => (Inner, Gesture) = (reader.Storable<ObjectAction>(nameof(Inner)), reader.Guid128(nameof(Gesture)));

    private ObjectAction Inner { get; }

    private Guid Gesture { get; }

    public override void Store(GrasshopperIO.IWriter writer) {
        base.Store(writer);
        writer.Guid128(nameof(Gesture), Gesture);
        writer.Storable(nameof(Inner), Inner);
    }

    public override bool Extends(Grasshopper2.Undo.Action action) => action is GestureAction { Gesture: var gesture, Inner: var inner } && gesture == Gesture && Inner.Extends(inner);

    protected override void PrepareUndoInternal(Document doc, IDocumentObject obj) => _ = Inner.PrepareUndo(doc);

    protected override void PerformUndoInternal(Document doc, IDocumentObject obj) => _ = Inner.PerformUndo(doc);

    protected override void PrepareRedoInternal(Document doc, IDocumentObject obj) => _ = Inner.PrepareRedo(doc);

    protected override void PerformRedoInternal(Document doc, IDocumentObject obj) => _ = Inner.PerformRedo(doc);
}
