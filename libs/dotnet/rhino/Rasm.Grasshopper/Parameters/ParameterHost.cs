using System.Runtime.CompilerServices;
using Eto.Forms;
using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Toolbar;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;
using Rhino;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IDefaultPin<out T> where T : notnull {
    public T Fallback { get; }
}

internal sealed class ParameterHost<TMarker, T> : BakeAwareParameter<T>, GrasshopperIO.ICustomIoId, IDeclaredParameter, IBakeAware
    where TMarker : IDefined<ObjectDefinition> where T : notnull {
    private static readonly ParameterDefinition<T> s_definition = (ParameterDefinition<T>)ObjectDeclaration<TMarker>.Definition;
    private static readonly FrozenSet<string> s_valueNames = (s_definition.Modifiers.Map(static modifier => modifier.Key) + s_definition.Settings.Bind(static setting => setting.Port.Key.Cons(setting.Port.Formerly)))
        .Map(static key => key.ToString())
        .ToFrozenSet(StringComparer.InvariantCultureIgnoreCase);

    private readonly ConditionalWeakTable<Tree<T>, StrongBox<BoundingBox>> _gripBounds = [];
    private readonly Option<StoredTree<T>> _stored;

    public ParameterHost() : base(s_definition.Label, s_definition.Access) => Initialize();

    public ParameterHost(Nomen nomen, Access access) : base(nomen, access) => Initialize();

    public ParameterHost(GrasshopperIO.IReader reader) : base(reader) {
        _stored = StoredTree<T>.Open(this, reader, identity);
        ModifyNameAndInfo(info: s_definition.Label.Info);
        AttachDefinition();
    }

    private void Initialize() {
        _ = s_definition.Initial.Iter(tree => LoadNewPersistentData(tree));
        AttachDefinition();
    }

    private void AttachDefinition() {
        _ = Conversions.Present(s_valueNames.Count > 0, CustomValues).Iter(values => {
            values.ValueChanged += ModifierChanged;
            values.ValueDeleted += ModifierChanged;
        });
        _ = s_definition.Bind(this);
    }

    public Guid CustomIoId => s_definition.Id;

    public override void Store(GrasshopperIO.IWriter writer) {
        base.Store(writer);
        _ = _stored.Iter(stored => stored.Restore(writer, PersistentData));
    }

    // --- [COLLECTION]

    public override ITree PersistentDataWeak { get => base.PersistentDataWeak; set => base.PersistentDataWeak = AcceptedValues<T>.Held(value); }

    public override IPresets? PresetsWeak => this.LosesPresetsInCluster ? null : base.PresetsWeak;

    protected override SolutionData CollectFromSources(Solution solution, CallStack stack, Guid[] inputs)
        => AcceptedValues<T>.Collected(this, solution, () => GetAllSourceTrees(solution, stack, inputs), () => base.CollectFromSources(solution, stack, inputs));

    // --- [DISPLAY]

    protected override IIcon IconInternal
        => s_definition.Iconed(typeof(TMarker), () => Optional(TypeAssistant).Map(static assistant => assistant.Icon).IfNone(() => base.IconInternal));

    protected override IAttributes CreateAttributes() => s_definition.Bodied(base.CreateAttributes);

    public override Control CreateValueControl() => s_definition.Editor(this).IfNone(base.CreateValueControl);

    public override bool DisplayCapable => s_definition.Display.IsSome || TypeAssistant is { ZupportsDraw: true };

    public bool Shades => s_definition.Display.IsNone && TypeAssistant is IModelParts { Shades: true };

    protected override void CreateDisplayFromTree(Tree<T> tree, DisplayBag bag, CancellationToken token) => s_definition.Display.IfNone(Drawn)(tree, bag, token);

    private void Drawn(Tree<T> tree, DisplayBag bag, CancellationToken token) {
        bool shaded = Shades && Kind is Kind.Output && FoundingObject is IDeclaredHost { Host.Shades: true };
        _ = Optional(TypeAssistant).Filter(static assistant => assistant.ZupportsDraw)
            .Map<Action<Pear<T>>>(assistant => assistant is DeclaredAssistant<T> declared ? pear => declared.Drawn(pear, bag, shaded) : pear => assistant.Draw(pear, bag))
            .Iter(draw => toSeq(tree.NonNullPears).TakeWhile(_ => !token.IsCancellationRequested).Iter(draw));
    }

    public override void AppendToInputPanel(InputPanel panel) {
        base.AppendToInputPanel(panel);
        Seq<BarItem> rows = s_definition.Grip.Map<BarItem>(grip => new PushButton(icon: null, new Nomen("Move Grip…", "Move a viewport grip of this parameter."), () =>
                _ = Session.Run(
                    from model in IO.lift(() => Conversions.Required(RhinoDoc.ActiveDoc, subject: InstanceId))
                    from edited in GripTool.Edit(model, this)
                    select unit).IfFail(static error => SolveNotice.Cancels(error) ? unit : Session.Failed(error))) {
            CloseOnActivate = true,
            Enabled = CanDrag,
        }).ToSeq();
        _ = s_definition.Panelled(this, panel, rows);
    }

    // --- [PICKING]

    protected override IPear? PickOneItem()
        => s_definition.Picking.Match(
            Some: static picking => Picked(picking.One),
            None: () => TypeDefinition.Declared<T>().Bind(static type => type.Pick).Match(
                Some: pick => Picked(pick(toSeq(PersistentData.NonNullPears).Head)),
                None: base.PickOneItem));

    protected override ITree? PickManyItems() => s_definition.Picking.Match(Some: static picking => Picked(picking.Items), None: base.PickManyItems);

    protected override ITree? PickRelatedItems()
        => s_definition.Picking.Bind(static picking => picking.Related)
            .Match(Some: static related => Picked(related.Pick), None: base.PickRelatedItems);

    protected override Nomen? PickRelatedItemsNomen => s_definition.Picking.Bind(static picking => picking.Related)
        .Match(Some: static related => related.Nomen, None: () => base.PickRelatedItemsNomen);

    private static TResult? Picked<TResult>(IO<Option<TResult>> pick) where TResult : class
        => Session.Run((
            from document in IO.lift(() => Conversions.Required(RhinoDoc.ActiveDoc, subject: typeof(T)))
            from started in IO.lift(() => Fault.Unless(Editor.BeginRhinoGetter(document), RhinoReason.Declined, typeof(T)))
            from value in pick
            select value).OnMainThread)
            .IfFail(static error => (SolveNotice.Cancels(error) ? unit : Session.Failed(error)).Return(Option<TResult>.None)).ValueUnsafe();

    // --- [MODIFIERS]

    bool IDeclaredParameter.HasActiveModifiers => s_definition.Modifiers.Exists(On);

    FrozenSet<string> IDeclaredParameter.ValueNames => s_valueNames;

    protected override void AppendCustomModifiers(InputPanel panel) {
        base.AppendCustomModifiers(panel);
        _ = Conversions.Present(!s_definition.Modifiers.IsEmpty, s_definition.Modifiers).Iter(modifiers => {
            using IDisposable category = panel.BeginCategory(nameof(Modifiers));
            _ = panel.AddBar(drawCategoryLabels: false, [.. modifiers.Map<BarItem>(modifier =>
                new RadioToggle(modifier.Icon, modifier.Nomen, On(modifier), on => _ = On(modifier) == on ? unit : ignore(Session.Run(Toggled(modifier, on)))) {
                    Optional = true,
                    OnColour = modifier.Colour.ToNullable(),
                })]);
        });
        _ = Conversions.Present(!s_definition.Settings.IsEmpty, s_definition.Settings).Iter(settings => {
            using IDisposable category = panel.BeginCategory(nameof(s_definition.Settings));
            _ = settings.Choose(setting => setting.Port.Row(this)).Iter(panel.Add);
        });
    }

    protected override ModifierIcons AppendModifierIcons(ModifierIcons icons)
        => (s_definition.Modifiers.Filter(On).Map(static modifier => (modifier.Icon, modifier.Nomen))
                + s_definition.Settings.Filter(setting => setting.Change(this).IsSome).Map(static setting => (setting.Icon, setting.Port.Nomen)))
            .Fold(base.AppendModifierIcons(icons), static (held, row) => held.Append(row.Icon, row.Nomen.Name, row.Nomen.Info));

    protected override SolutionData ProcessResult(Solution solution, SolutionData intermediateResult) {
        Seq<ParameterModifier<T>> enabled = s_definition.Modifiers.Filter(On).Strict();
        Seq<Func<T, Fin<T>>> changes = s_definition.Settings.Choose(setting => setting.Change(this)).Strict();
        _ = (s_definition.HandlesCollection || !enabled.IsEmpty || !changes.IsEmpty ? Optional(intermediateResult.Tree() as Tree<T>) : None).Iter(tree => {
            using EnvIO scope = EnvIO.New(token: solution.Token);
            IO<Tree<T>> changed = s_definition.Collected(tree)
                .Bind(items => IO.lift(() => changes.IsEmpty ? items : items.MapItems(item => changes.FoldM(item, static (held, change) => change(held)).As(), solution.Token)));
            IO<Tree<T>> work = enabled.Fold(changed, static (held, modifier) => held.Bind(modifier.Apply));
            _ = Session.Run(work.Scoped(Some(scope))).Match(
                Succ: processed => fun(() => intermediateResult.SetTree(processed))(),
                Fail: error => solution.Token.IsCancellationRequested ? unit : fun(() => {
                    intermediateResult.SetTree(Garden.TreeEmpty<T>());
                    intermediateResult.AddMessage(Message.Error(Nomen.Name, error.Message));
                })());
        });
        return base.ProcessResult(solution, intermediateResult);
    }

    private IO<Unit> Toggled(ParameterModifier<T> modifier, bool on) {
        string key = modifier.Key.ToString();
        void Write(KeyedValues values) => values.Set(key, on);
        return IO.lift(() => Document is { } document
            ? document.Edit(("Toggle", modifier.Nomen.Name), DocumentEdit.SetCustomValue(this, key, Write, Effects.ExpireSolution | Effects.ExpireLayout)).Map(unit)
            : IO.lift(() => Write(CustomValues))).Flatten().OnMainThread;
    }

    private bool On(ParameterModifier<T> modifier) => CustomValues.Get(modifier.Key.ToString(), @default: false);

    private void ModifierChanged(object? sender, KeyValueEventArgs args)
        => _ = Conversions.Present(args.Key is { } key && s_valueNames.Contains(key), unit).Iter(_ => {
            ClearModifierIcons();
            FoundingObject?.Attributes?.InvalidateLayout();
            OnLayoutChanged();
        });

    // --- [DRAGGING]

    public bool CanDrag => s_definition.Grip.IsSome && !this.IsDriven();

    public BoundingBox DragBounds
        => s_definition.Grip
            .Filter(_ => CanDrag)
            .Bind(static grip => grip.Bounds)
            .Map(bounds => _gripBounds.GetValue(PersistentData, tree => new StrongBox<BoundingBox>(
                toSeq(tree.NonNullItems).Fold(Some(BoundingBox.Empty), (box, item) =>
                    from held in box
                    let next = bounds(item)
                    where next.IsValid
                    select BoundingBox.Union(held, next)).IfNone(BoundingBox.Unset))).Value)
            .IfNone(BoundingBox.Unset);

    public bool HitShape(DragRay ray, Func<MetaData, bool> isHidden, out DragHit? hit)
        => (hit = s_definition.Grip.Filter(_ => CanDrag)
            .Match(Some: grip => grip.Nearest(this, ray, isHidden),
                None: static () => null)) is not null;

    public bool DragShape(Vector3d motion, DragHit hit)
        => ReferenceEquals(hit.Object, this) && hit.Tag is GripDrag<T> drag && drag.Move(motion);

    // --- [BAKING]

    public override bool BakeCapable => Optional(State?.Data?.Tree()).Filter(static tree => tree.ItemCount > 0).Bind(tree => s_definition.Bakes(new Bake(Nomen.Name, InstanceId, tree))).IsSome;

    string[] IBakeAware.BakeShapes(BakeContext context, BakeUpdateMode mode)
        => Optional(State?.Data?.Tree()).Map(tree => Bake.Shapes(s_definition.Bakes, context, mode, (context.ProcessGuid, tree))).IfNone([]);
}

internal sealed class PinHost<TMarker, T> : Pin<T>, GrasshopperIO.ICustomIoId, IDefaultPin<T> where TMarker : IDefined<ObjectDefinition> where T : notnull {
    private static readonly PinDefinition<T> s_definition = (PinDefinition<T>)ObjectDeclaration<TMarker>.Definition;
    private static readonly GrasshopperIO.Name s_value = new(nameof(Fallback));

    private readonly Option<StoredTree<T>> _stored;

    public PinHost() : base(s_definition.Label) {
        _ = s_definition.Code.Iter(code => FallbackName = code);
        LoadNewPersistentData(s_definition.Fallback);
        _ = s_definition.Bind(this);
    }

    public PinHost(GrasshopperIO.IReader reader) : base(reader) {
        ModifyNameAndInfo(s_definition.Label.Name, s_definition.Label.Info);
        _stored = StoredTree<T>.Open(this, reader, tree => tree.ItemCount > 0 ? tree : Garden.TreeFromList([reader.HasItemOrNode(s_value)
            ? StoredForm.Of<T>().Read(reader, s_value).IfFail(static error => Session.Failed(error).Return(s_definition.Fallback))
            : s_definition.Fallback]));
        _ = s_definition.Bind(this);
    }

    public Guid CustomIoId => s_definition.Id;

    public override Guid PinTypeId => s_definition.Id;

    public T Fallback => s_definition.Fallback;

    public override ITree PersistentDataWeak { get => base.PersistentDataWeak; set => base.PersistentDataWeak = AcceptedValues<T>.Held(value); }

    public override IPresets? PresetsWeak => this.LosesPresetsInCluster ? null : base.PresetsWeak;

    protected override SolutionData CollectFromSources(Solution solution, CallStack stack, Guid[] inputs)
        => AcceptedValues<T>.Collected(this, solution, () => GetAllSourceTrees(solution, stack, inputs), () => base.CollectFromSources(solution, stack, inputs));

    protected override IIcon IconInternal
        => s_definition.Iconed(typeof(TMarker), () => Optional(TypeAssistant).Map(static assistant => assistant.Icon).IfNone(() => base.IconInternal));

    protected override IAttributes CreateAttributes() => s_definition.Bodied(base.CreateAttributes);

    public override Control CreateValueControl() => s_definition.Editor(this).IfNone(base.CreateValueControl);

    public override void AppendToInputPanel(InputPanel panel) {
        base.AppendToInputPanel(panel);
        _ = s_definition.Editor(this).Iter(control => panel.Add(control));
        _ = s_definition.Panelled(this, panel, []);
    }

    public override void Store(GrasshopperIO.IWriter writer) {
        _ = Optional(TypeAssistant).Filter(static assistant => assistant.ZupportsReadWrite).Match(
            Some: static _ => unit,
            None: () => StoredForm.Of<T>().Write(writer, s_value, toSeq(PersistentData.NonNullItems).Head.IfNone(Fallback)).IfFail(static error => Session.Failed(error)));
        base.Store(writer);
        _ = _stored.Iter(stored => stored.Restore(writer, PersistentData));
    }
}

internal sealed class TypeParameter<TMarker, T> : IDefined<ObjectDefinition> where TMarker : IDefined<TypeDefinition> where T : notnull {
    private static readonly TypeDefinition<T> s_type = (TypeDefinition<T>)TypeDefinition.Binding<TMarker>.Definition;

    internal static ParameterDefinition<T> Definition { get; } = s_type.Parameter(new ParameterDefinition<T>(s_type.Id));

    static ObjectDefinition IDefined<ObjectDefinition>.Definition => Definition;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AcceptedValues<T> where T : notnull {
    private static Option<DeclaredAssistant<T>> Gathering => TypeDefinition.Assistant<T>().Filter(static assistant => assistant.Gathers);

    internal static SolutionData Collected(IParameter owner, Solution solution, Func<ITree[]> sources, Func<SolutionData> native)
        => Gathering.Match(
            Some: assistant => {
                ITree[] trees = sources();
                owner.PostProcessInputTrees?.Invoke(trees);
                return assistant.Collected(solution, trees);
            },
            None: native);

    internal static ITree Held(ITree value)
        => value is null ? Garden.TreeEmpty<T>() : value is Tree<T> ? value : Gathering.Map<ITree>(assistant => assistant.Taken(value, new ConversionRecord(), CancellationToken.None)).IfNone(value);
}
