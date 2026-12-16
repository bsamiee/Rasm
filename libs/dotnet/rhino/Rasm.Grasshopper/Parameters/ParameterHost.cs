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
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Types;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IValuePin<out T> where T : notnull {
    public T Value { get; }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ParameterHost<TMarker, T> : BakeAwareParameter<T>, GrasshopperIO.ICustomIoId, IDragAware, IBakeAware
    where TMarker : IDefined<ObjectDefinition> where T : notnull {
    private static readonly ParameterDefinition<T> s_definition = (ParameterDefinition<T>)TMarker.Definition;

    // --- [CONSTRUCTION]

    public ParameterHost() : base(s_definition.Nomen.IfNone(static () => new Nomen(Naming.Format<T>(casing: Prose.GrammarCasing.Upper), "")), s_definition.Access) => s_definition.Attach(this);

    public ParameterHost(Nomen nomen, Access access) : base(nomen, access) => s_definition.Attach(this);

    public ParameterHost(GrasshopperIO.IReader reader) : base(reader) => s_definition.Attach(this);

    // --- [IDENTITY]

    public Guid CustomIoId => s_definition.Id;

    protected override IIcon IconInternal => s_definition.Icon.IfNone(() => Optional(TypeAssistant).Map(static assistant => assistant.Icon).IfNone(() => base.IconInternal));

    private static Option<TypeDefinition<T>> Declared => TypeDefinition.Declared(typeof(T)).Bind(static held => held is TypeDefinition<T> typed ? Some(typed) : None);

    protected override IAttributes CreateAttributes() => s_definition.Bodied(base.CreateAttributes);

    // --- [VALUES]

    public override IPresets PresetsWeak {
        get {
            Presets<T> offered = new();
            (s_definition.Presets + Declared.Map(static type => type.Presets).IfNone([])).Iter(preset => ignore(offered.Add(preset)));
            return offered;
        }
    }

    public override Control CreateValueControl()
        => (s_definition.Control || Declared.Bind(static type => type.Control)).Map(control => control(this)).IfNone(base.CreateValueControl);

    // --- [DISPLAY]

    public override bool DisplayCapable => s_definition.Display.IsSome || TypeAssistant is { ZupportsDraw: true };

    protected override void CreateDisplayFromTree(Tree<T> tree, DisplayBag bag, CancellationToken token) => s_definition.Display.IfNone(Drawn)(tree, bag, token);

    private void Drawn(Tree<T> tree, DisplayBag bag, CancellationToken token)
        => toSeq(tree.NonNullPears).TakeWhile(_ => !token.IsCancellationRequested).Iter(pear => TypeAssistant.Draw(pear, bag));

    // --- [PICKING]

    protected override IPear? PickOneItem()
        => s_definition.Picking.Match(
            Some: static picking => Picked(picking.One).Bind(static found => found).Match(Some: static value => (IPear?)Garden.Pear(value), None: static () => null),
            None: base.PickOneItem);

    protected override ITree? PickManyItems()
        => s_definition.Picking.Match(
            Some: static picking => Listed(Picked(picking.Many.IfNone(() => Repeated(picking.One)))),
            None: base.PickManyItems);

    protected override ITree? PickRelatedItems() => Listed(s_definition.Picking.Bind(static picking => picking.Related).Bind(static related => Picked(related.Pick)));

    protected override Nomen? PickRelatedItemsNomen => s_definition.Picking.Bind(static picking => picking.Related).Map(static related => related.Nomen).ValueUnsafe();

    private static Option<TResult> Picked<TResult>(IO<TResult> pick) => Optional(RhinoDoc.ActiveDoc).Exists(Editor.BeginRhinoGetter) ? Session.Run(pick).ToOption() : None;

    private static IO<Seq<T>> Repeated(IO<Option<T>> one)
        => one.Bind(found => found.Match(Some: value => Repeated(one).Map(rest => (Seq<T>)[value, .. rest]), None: static () => IO.pure(Seq<T>())));

    private static ITree? Listed(Option<Seq<T>> picked)
        => picked.Filter(static items => !items.IsEmpty).Match(Some: static items => (ITree?)Garden.TreeFromList(items), None: static () => null);

    public override void AppendToInputPanel(InputPanel panel) {
        base.AppendToInputPanel(panel);
        _ = s_definition.Panelled(this, panel, []);
    }

    // --- [MODIFIERS]

    protected override void AppendCustomModifiers(InputPanel panel) {
        base.AppendCustomModifiers(panel);
        using IDisposable category = panel.BeginCategory(nameof(Modifiers));
        s_definition.Modifiers.Iter(modifier => ignore(panel.AddCheck(modifier.Nomen.Name, On(modifier), on => Toggled(modifier, on), modifier.Nomen.Info)));
    }

    protected override ModifierIcons AppendModifierIcons(ModifierIcons icons)
        => s_definition.Modifiers.Filter(On).Fold(base.AppendModifierIcons(icons), static (held, modifier) => held.Append(modifier.Icon, modifier.Nomen.Name, modifier.Nomen.Info));

    protected override SolutionData ProcessResult(Solution solution, SolutionData intermediateResult)
        => base.ProcessResult(solution, intermediateResult.Tree() switch {
            Tree<T> tree => Session.Run(use(() => EnvIO.New(token: solution.Token))
                    .Bind(scope => IO.liftVAsync(_ => s_definition.Modifiers.Filter(On).Fold(s_definition.Collected(tree), static (work, modifier) => work.Bind(modifier.Apply)).RunAsync(scope)))
                    .Bracket())
                .Match(
                    Succ: processed => {
                        intermediateResult.SetTree(processed);
                        return intermediateResult;
                    },
                    Fail: error => {
                        intermediateResult.AddMessage(Message.Error(Nomen.Name, error.Message));
                        return intermediateResult;
                    }),
            _ => intermediateResult,
        });

    private bool On(ParameterModifier<T> modifier) => CustomValues.Get(modifier.Key.Label, @default: false);

    private void Toggled(ParameterModifier<T> modifier, bool on) {
        AddUndoRecord(new VerbNoun("Toggle", modifier.Nomen.Name), new CustomValueAction(this, modifier.Key.Label));
        CustomValues.Set(modifier.Key.Label, on);
        Expire();
        _ = Document?.Solution.Start();
    }

    // --- [DRAGGING]

    public BoundingBox DragBounds
        => s_definition.Grip
            .Map(grip => toSeq(PersistentData.NonNullItems).Fold(BoundingBox.Empty, (box, item) => BoundingBox.Union(box, grip.Bounds(item))))
            .IfNone(BoundingBox.Empty);

    public bool HitShape(DragRay ray, Func<MetaData, bool> isHidden, out DragHit? hit)
        => (hit = s_definition.Grip
            .Bind(grip => Optional(toSeq(PersistentData.Paths.Forwards)
                .Map((path, twig) => toSeq(PersistentData.Twigs[twig].Pears).Choose((index, pear) => Optional(pear)
                    .Filter(held => !isHidden(held.Meta))
                    .Bind(held => grip.Hit(held.Item, ray))
                    .Map(point => ray.CreateHitAt(this, point, new Site(path, index), grip.Kind))))
                .Bind(static hits => hits)
                .MinBy(static candidate => candidate.Separation)))
            .Match(Some: static found => (DragHit?)found, None: static () => null)) is not null;

    public bool DragShape(Vector3d motion, DragHit hit)
        => s_definition.Grip
            .Bind(grip => Optional(PersistentData.Twigs[hit.Site.Path])
                .Bind(twig => Optional(twig[hit.Site.Item]))
                .Map(pear => pear.WithItem(grip.Drag(pear.Item, hit.PointOnShape, motion))))
            .Map(dragged => {
                Guid gesture = hit.Tag is Guid held ? held : Guid.NewGuid();
                hit.Tag = gesture;
                AddUndoRecord(new VerbNoun("Drag", Nomen.Name), new PersistentDataAction(this, gesture));
                PersistentData = PersistentData.WithSite(hit.Site, dragged);
                Document?.Solution.DelayedExpire(this);
                return true;
            })
            .IfNone(noneValue: false);

    // --- [BAKING]

    public override bool BakeCapable => base.BakeCapable && Optional(State?.Data?.Tree()).Bind(tree => s_definition.Bakes(new Bake(Nomen.Name, InstanceId, tree))).IsSome;

    string[] IBakeAware.BakeShapes(BakeContext context, BakeUpdateMode mode)
        => Optional(State?.Data?.Tree()).Map(tree => Bake.Shapes(s_definition.Bakes, context, mode, (context.ProcessGuid, tree))).IfNone([]);
}

internal sealed class PinHost<TMarker, T> : Pin<T>, GrasshopperIO.ICustomIoId, IValuePin<T> where TMarker : IDefined<ObjectDefinition> where T : notnull {
    private static readonly PinDefinition<T> s_definition = (PinDefinition<T>)TMarker.Definition;

    private static readonly Option<TypeDefinition<T>> s_type = TypeDefinition.Declared(typeof(T)).Bind(static held => held is TypeDefinition<T> typed ? Some(typed) : None);

    private static readonly StoredForm<T> s_storage = s_type.Map(static type => type.Storage).IfNone(ShapeArchive.Stored<T>);

    // --- [CONSTRUCTION]

    public PinHost() : base(s_definition.Nomen.IfNone(static () => new Nomen(Naming.Format<T>(casing: Prose.GrammarCasing.Upper), ""))) {
        LoadNewPersistentData(s_definition.Fallback);
        _ = s_definition.Attach(this);
    }

    public PinHost(GrasshopperIO.IReader reader) : base(reader) {
        LoadNewPersistentData(s_storage.Read(reader, nameof(Value)).IfFail(s_definition.Fallback));
        _ = s_definition.Attach(this);
    }

    // --- [IDENTITY]

    public Guid CustomIoId => s_definition.Id;

    public override Guid PinTypeId => s_definition.Id;

    // --- [VALUES]

    public T Value => toSeq(PersistentData.NonNullItems).Head.IfNone(s_definition.Fallback);

    protected override IAttributes CreateAttributes() => s_definition.Bodied(base.CreateAttributes);

    public override void AppendToInputPanel(InputPanel panel) {
        base.AppendToInputPanel(panel);
        s_type.Bind(static type => type.Control).Iter(control => panel.Add(control(this)));
        _ = s_definition.Panelled(this, panel, []);
    }

    public override void Store(GrasshopperIO.IWriter writer) {
        ignore(s_storage.Write(writer, nameof(Value), Value).IfFail(static error => Session.Failed(error)));
        base.Store(writer);
    }
}

internal sealed class TypeParameter<TMarker, T> : IDefined<ObjectDefinition> where TMarker : IDefined<TypeDefinition> where T : notnull {
    static ObjectDefinition IDefined<ObjectDefinition>.Definition { get; } = ((TypeDefinition<T>)TMarker.Definition).Parameter(new ParameterDefinition<T>(TMarker.Definition.Id));
}
