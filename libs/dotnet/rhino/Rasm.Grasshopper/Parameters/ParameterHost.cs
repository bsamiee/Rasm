using System.Runtime.CompilerServices;
using Eto.Forms;
using Grasshopper2;
using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Types;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Toolbar;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Types;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IDefaultPin<out T> where T : notnull {
    public T Fallback { get; }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ParameterHost<TMarker, T> : BakeAwareParameter<T>, GrasshopperIO.ICustomIoId, IGripSource, IParameterModifiers, IBakeAware
    where TMarker : IDefined<ObjectDefinition> where T : notnull {
    private static readonly ParameterDefinition<T> s_definition = (ParameterDefinition<T>)TMarker.Definition;
    private static readonly FrozenSet<string> s_modifierKeys = s_definition.Modifiers
        .Map(static modifier => modifier.Key.ToString())
        .ToFrozenSet(StringComparer.InvariantCultureIgnoreCase);

    // --- [CONSTRUCTION]

    public ParameterHost() : base(s_definition.Nomen.IfNone(static () => new Nomen(Naming.Format<T>(casing: Prose.GrammarCasing.Upper), "")), s_definition.Access) => Initialize();

    public ParameterHost(Nomen nomen, Access access) : base(nomen, access) => Initialize();

    public ParameterHost(GrasshopperIO.IReader reader) : base(reader) => AttachDefinition();

    private void Initialize() {
        _ = s_definition.Initial.Iter(tree => LoadNewPersistentData(tree));
        AttachDefinition();
    }

    private void AttachDefinition() {
        _ = (s_definition.Presets + TypeDefinition.Declared<T>().Map(static type => type.Presets).IfNone([]))
            .Iter(preset => ignore(Presets.Add(preset)));
        _ = Conversions.Present(!s_modifierKeys.IsEmpty, CustomValues).Iter(values => {
            values.ValueChanged += ModifierChanged;
            values.ValueDeleted += ModifierChanged;
        });
        _ = s_definition.Attach(this);
    }

    // --- [IDENTITY]

    public Guid CustomIoId => s_definition.Id;

    protected override IIcon IconInternal
        => s_definition.Iconed(typeof(TMarker), () => Optional(TypeAssistant).Map(static assistant => assistant.Icon).IfNone(() => base.IconInternal));

    protected override IAttributes CreateAttributes() => s_definition.Bodied(base.CreateAttributes);

    // --- [VALUES]

    public override Control CreateValueControl()
        => (s_definition.Control || TypeDefinition.Declared<T>().Bind(static type => type.Control)).Map(control => control(this)).IfNone(base.CreateValueControl);

    // --- [DISPLAY]

    public override bool DisplayCapable => s_definition.Display.IsSome || TypeAssistant is { ZupportsDraw: true };

    protected override void CreateDisplayFromTree(Tree<T> tree, DisplayBag bag, CancellationToken token)
        => s_definition.Display.IfNone((items, target, cancellation) => Optional(TypeAssistant).Filter(static assistant => assistant.ZupportsDraw)
            .Iter(assistant => toSeq(items.NonNullPears).TakeWhile(_ => !cancellation.IsCancellationRequested).Iter(pear => assistant.Draw(pear, target))))(tree, bag, token);

    // --- [PICKING]

    protected override IPear? PickOneItem()
        => s_definition.Picking.Match(
            Some: static picking => Picked(picking.One).Bind(static found => found).ValueUnsafe(),
            None: () => TypeDefinition.Declared<T>().Bind(static type => type.Pick).Match(
                Some: pick => Picked(pick(toSeq(PersistentData.NonNullPears).Head)).Bind(static held => held).ValueUnsafe(),
                None: base.PickOneItem));

    protected override ITree? PickManyItems() => s_definition.Picking.Match(Some: static picking => Listed(picking.Items), None: base.PickManyItems);

    protected override ITree? PickRelatedItems()
        => s_definition.Picking.Bind(static picking => picking.Related)
            .Match(Some: static related => Listed(related.Pick), None: base.PickRelatedItems);

    protected override Nomen? PickRelatedItemsNomen => s_definition.Picking.Bind(static picking => picking.Related)
        .Match(Some: static related => related.Nomen, None: () => base.PickRelatedItemsNomen);

    private static Option<TResult> Picked<TResult>(IO<TResult> pick)
        => Session.Run((
            from document in IO.lift(() => Conversions.Required(RhinoDoc.ActiveDoc, subject: typeof(T)))
            from started in IO.lift(() => Fault.Unless(Editor.BeginRhinoGetter(document), RhinoReason.Declined, typeof(T)))
            from value in pick
            select value).OnMainThread).Match(
                Succ: Some,
                Fail: static error => (error.IsCancellation || error.Is(Errors.Cancelled) ? unit : Session.Failed(error)).Return(Option<TResult>.None));

    private static ITree? Listed(IO<Option<Tree<T>>> pick) => Picked(pick).Bind(static items => items).ValueUnsafe();

    public override void AppendToInputPanel(InputPanel panel) {
        base.AppendToInputPanel(panel);
        _ = s_definition.Grip.Iter(_ => ignore(panel.AddBar(drawCategoryLabels: false,
            new PushButton(icon: null, new Nomen("Move Grip…", "Move a viewport grip of this parameter."), () =>
                _ = Session.Run(
                    from model in IO.lift(() => Conversions.Required(RhinoDoc.ActiveDoc, subject: InstanceId))
                    from edited in GripTool.Edit(model, this)
                    select edited).Map(unit).IfFail(static error => error.IsCancellation || error.Is(Errors.Cancelled) ? unit : Session.Failed(error))) {
                CloseOnActivate = true,
                Enabled = CanDrag,
            })));
        _ = s_definition.Panelled(this, panel, []);
    }

    // --- [MODIFIERS]

    bool IParameterModifiers.HasActiveModifiers => s_definition.Modifiers.Exists(On);

    protected override void AppendCustomModifiers(InputPanel panel) {
        base.AppendCustomModifiers(panel);
        _ = Conversions.Present(!s_definition.Modifiers.IsEmpty, s_definition.Modifiers).Iter(modifiers => {
            using IDisposable category = panel.BeginCategory(nameof(Modifiers));
            _ = panel.AddBar(drawCategoryLabels: false, [.. modifiers.Map<BarItem>(modifier =>
                new RadioToggle(modifier.Icon, modifier.Nomen, On(modifier), on => _ = On(modifier) == on ? unit : fun(() => {
                    string key = modifier.Key.ToString();
                    AddUndoRecord(new VerbNoun("Toggle", modifier.Nomen.Name), new CustomValueAction(this, key, Effects.ExpireSolution | Effects.ExpireLayout));
                    CustomValues.Set(key, on);
                    Solutions.Schedule(this);
                })()) {
                    Optional = true,
                    OnColour = modifier.Colour.ToNullable(),
                })]);
        });
    }

    protected override ModifierIcons AppendModifierIcons(ModifierIcons icons)
        => s_definition.Modifiers.Filter(On).Fold(base.AppendModifierIcons(icons), static (held, modifier) => held.Append(modifier.Icon, modifier.Nomen.Name, modifier.Nomen.Info));

    protected override SolutionData ProcessResult(Solution solution, SolutionData intermediateResult) {
        Seq<ParameterModifier<T>> enabled = s_definition.Modifiers.Filter(On).Strict();
        _ = (s_definition.HandlesCollection || !enabled.IsEmpty ? Optional(intermediateResult.Tree() as Tree<T>) : None).Iter(tree => {
            using EnvIO scope = EnvIO.New(token: solution.Token);
            IO<Tree<T>> work = enabled.Fold(s_definition.Collected(tree), static (held, modifier) => held.Bind(modifier.Apply));
            _ = Session.Run(work.Scoped(Some(scope))).Match(
                Succ: processed => fun(() => intermediateResult.SetTree(processed))(),
                Fail: error => error.IsCancellation || error.Is(Errors.Cancelled)
                    ? unit : fun(() => intermediateResult.AddMessage(Message.Error(Nomen.Name, error.Message)))());
        });
        return base.ProcessResult(solution, intermediateResult);
    }

    private bool On(ParameterModifier<T> modifier) => CustomValues.Get(modifier.Key.ToString(), @default: false);

    private void ModifierChanged(object? sender, KeyValueEventArgs args)
        => _ = Conversions.Present(args.Key is { } key && s_modifierKeys.Contains(key), unit).Iter(_ => {
            ClearModifierIcons();
            FoundingObject?.Attributes?.InvalidateLayout();
            OnLayoutChanged();
        });

    // --- [DRAGGING]

    private sealed record GripBounds(BoundingBox Value);

    private readonly ConditionalWeakTable<Tree<T>, GripBounds> _gripBounds = [];

    public bool CanDrag => s_definition.Grip.IsSome && !this.IsDriven();

    public BoundingBox DragBounds
        => s_definition.Grip
            .Filter(_ => CanDrag)
            .Bind(static grip => grip.Bounds)
            .Map(bounds => _gripBounds.GetValue(PersistentData, tree => new GripBounds(
                toSeq(tree.NonNullItems).Fold(Some(BoundingBox.Empty), (box, item) =>
                    from held in box
                    let next = bounds(item)
                    where next.IsValid
                    select BoundingBox.Union(held, next)).IfNone(BoundingBox.Unset))).Value)
            .IfNone(BoundingBox.Unset);

    public bool HitShape(DragRay ray, Func<MetaData, bool> isHidden, out DragHit? hit)
        => (hit = s_definition.Grip.Filter(_ => CanDrag)
            .Match(Some: grip => grip.Nearest(this, this, PersistentData, ray, isHidden, TypeAssistant is { ZupportsTransform: true }, () => CanDrag),
                None: static () => null)) is not null;

    public bool DragShape(Vector3d motion, DragHit hit)
        => ReferenceEquals(hit.Object, this) && hit.Tag is GripDrag<T> drag && drag.Move(motion);

    // --- [BAKING]

    public override bool BakeCapable => Optional(State?.Data?.Tree()).Filter(static tree => tree.ItemCount > 0).Bind(tree => s_definition.Bakes(new Bake(Nomen.Name, InstanceId, tree))).IsSome;

    string[] IBakeAware.BakeShapes(BakeContext context, BakeUpdateMode mode)
        => Optional(State?.Data?.Tree()).Map(tree => Bake.Shapes(s_definition.Bakes, context, mode, (context.ProcessGuid, tree))).IfNone([]);
}

internal sealed class PinHost<TMarker, T> : Pin<T>, GrasshopperIO.ICustomIoId, IDefaultPin<T> where TMarker : IDefined<ObjectDefinition> where T : notnull {
    private static readonly PinDefinition<T> s_definition = (PinDefinition<T>)TMarker.Definition;

    private static readonly StoredForm<T> s_storage = TypeDefinition.Declared<T>().Map(static type => type.Storage).IfNone(ShapeArchive.Stored<T>);

    // --- [CONSTRUCTION]

    public PinHost() : base(s_definition.Nomen.IfNone(static () => new Nomen(Naming.Format<T>(casing: Prose.GrammarCasing.Upper), ""))) {
        _ = s_definition.Code.Iter(code => FallbackName = code);
        LoadNewPersistentData(s_definition.Fallback);
        AttachDefinition();
    }

    public PinHost(GrasshopperIO.IReader reader) : base(reader) {
        _ = Optional(PersistentData).Filter(static tree => tree.ItemCount is 0).Iter(_ =>
            LoadNewPersistentData(reader.HasItemOrNode(nameof(Value))
                ? s_storage.Read(reader, nameof(Value)).IfFail(static error => Session.Failed(error).Return(s_definition.Fallback))
                : s_definition.Fallback));
        AttachDefinition();
    }

    private void AttachDefinition() {
        _ = (s_definition.Presets + TypeDefinition.Declared<T>().Map(static type => type.Presets).IfNone([]))
            .Iter(preset => ignore(Presets.Add(preset)));
        _ = s_definition.Attach(this);
    }

    // --- [IDENTITY]

    public Guid CustomIoId => s_definition.Id;

    public override Guid PinTypeId => s_definition.Id;

    // --- [VALUES]

    public T Fallback => s_definition.Fallback;

    protected override IIcon IconInternal
        => s_definition.Iconed(typeof(TMarker), () => Optional(TypeAssistant).Map(static assistant => assistant.Icon).IfNone(() => base.IconInternal));

    protected override IAttributes CreateAttributes() => s_definition.Bodied(base.CreateAttributes);

    public override Control CreateValueControl()
        => (s_definition.Control || TypeDefinition.Declared<T>().Bind(static type => type.Control)).Map(control => control(this)).IfNone(base.CreateValueControl);

    public override void AppendToInputPanel(InputPanel panel) {
        base.AppendToInputPanel(panel);
        _ = (s_definition.Control || TypeDefinition.Declared<T>().Bind(static type => type.Control)).Iter(control => panel.Add(control(this)));
        _ = s_definition.Panelled(this, panel, []);
    }

    public override void Store(GrasshopperIO.IWriter writer) {
        _ = Optional(TypeAssistant).Filter(static assistant => assistant.ZupportsReadWrite).Match(
            Some: static _ => unit,
            None: () => s_storage.Write(writer, nameof(Value), toSeq(PersistentData.NonNullItems).Head.IfNone(Fallback)).IfFail(static error => Session.Failed(error)));
        base.Store(writer);
    }
}

internal sealed class TypeParameter<TMarker, T> : IDefined<ObjectDefinition> where TMarker : IDefined<TypeDefinition> where T : notnull {
    private static readonly TypeDefinition<T> s_type = (TypeDefinition<T>)TMarker.Definition;

    internal static ParameterDefinition<T> Definition { get; } = s_type.Parameter(new ParameterDefinition<T>(s_type.Id));

    static ObjectDefinition IDefined<ObjectDefinition>.Definition => Definition;
}
