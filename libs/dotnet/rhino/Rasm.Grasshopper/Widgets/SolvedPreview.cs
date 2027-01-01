using System.Runtime.CompilerServices;
using Grasshopper2.Components;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Rasm.Editing;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class SolvedPreview(Component owner) : WidgetInstances(owner) {
    private sealed record Scene(SolutionData Result, WidgetPreview Display, Option<uint> Model);

    private sealed record Adoption(Scene Scene, ObjectSolutionState State, Option<WidgetPresentation> Receipt, BoundingBox Bounds);

    private sealed record Drawing(Map<int, (Widget Widget, WidgetMarks Marks)> Rows, WidgetPreview Display, Option<NodaTime.Duration> Playback) {
        private WidgetMarks Unmarked { get; } = Display.Marks(MetaData.Empty, None);

        internal Widget Shown
            => Monoid.combine(Rows.ToSeq().Map(static row => row.Value.Widget.In(new Key.Ordinal((uint)row.Key))));

        internal Widget Projected(Widget widget, Tolerances tolerances)
            => Display.Project(widget, tolerances.Absolute, WidgetStyleSheet.Empty, part => part.HoverInstance.Bind(static key => key.Segments.Head)
                .Bind(first => first is Key.Ordinal ordinal ? Rows.Find((int)ordinal.Index) : None).Map(static row => row.Marks).IfNone(Unmarked));
    }

    private static readonly WidgetDefinition<Drawing> s_definition = new(static state => state.Value.Shown);

    private readonly ModelDrawing _model = new();
    private readonly ConditionalWeakTable<SolutionData, Lazy<Seq<(Option<Guid> Output, MetaData Meta, PlacedShape Shape, bool Raised)>>> _shapes = [];

    private readonly Atom<Option<Drawing>> _drawing = Atom(Option<Drawing>.None);
    private readonly Atom<Option<Adoption>> _adopted = Atom(Option<Adoption>.None);
    private readonly Ref<Option<Owned<(uint Model, ShownWidget Widget)>>> _mount = Ref(Option<Owned<(uint, ShownWidget)>>.None);
    private readonly Ref<HashMap<(uint Model, int Index), Owned<Func<RhinoDoc, IO<Unit>>>>> _held = Ref(HashMap<(uint, int), Owned<Func<RhinoDoc, IO<Unit>>>>());

    // --- [SOLUTION]

    private static Seq<IterationPreview> Solved(SolutionData result)
        => result.CustomData.Get(nameof(IterationPreview), out Seq<IterationPreview> rows) ? rows : [];

    private Seq<(Option<Guid> Output, MetaData Meta, PlacedShape Shape, bool Raised)> Shapes(SolutionData result)
        => _shapes.GetValue(result, solved => new(() => {
            Seq<(Option<Guid> Output, MetaData Meta, PlacedShape Shape, bool Raised)> stated = Solved(solved).Bind(static row => row.Preview is Seq<ModelPart> parts
                ? PlacedShape.Of(parts).Map(shape => (row.Output, row.Meta, shape, true)) : []).Strict();
            HashSet<Guid> replaced = toHashSet(stated.Choose(static row => row.Output));
            return stated + (from output in toSeq(Owner.Parameters.Outputs).Filter(output => !replaced.Contains(output.InstanceId) && output is IDeclaredParameter { Shades: true }).Strict()
                             from declared in Optional(output.TypeAssistantWeak as IModelParts).ToSeq()
                             from tree in Optional(solved.Tree(output.InstanceId)).ToSeq()
                             from pear in toSeq(tree.NonNullPears)
                             from shape in PlacedShape.Of(declared.PartsOf(pear))
                             select (Output: Some(output.InstanceId), pear.Meta, Shape: shape, Raised: false)).Strict();
        })).Value;

    private Seq<MaterialSurfaces> Surfaces(Scene scene)
        => scene.Model.IsNone || !scene.Display.Meshes ? []
            : MaterialSurfaces.Of(Shapes(scene.Result).Filter(row => row.Output.ForAll(scene.Display.Displayed.Contains))
                .Map(row => (row.Shape, row.Output, row.Raised, Shown: !scene.Display.Rules.DoesHide(row.Meta))).Strict());

    internal override Unit Drawn(SolutionData result, DisplayBag bag, CancellationToken token) {
        HashSet<Guid> displayed = WidgetPreview.DisplayedBy(Owner);
        _ = Shapes(result).TakeWhile(_ => !token.IsCancellationRequested).Filter(row => row.Raised && row.Output.ForAll(displayed.Contains))
            .Iter(row => row.Shape.Drawn(row.Meta, bag, shaded: true));
        return Solved(result).Choose(row => row.Preview is Action<DisplayBag, CancellationToken> draw && row.Output.ForAll(displayed.Contains)
                && bag.Rules?.DoesHide(row.Meta) is not true ? Some(draw) : None)
            .TakeWhile(_ => !token.IsCancellationRequested).Iter(draw => draw(bag, token));
    }

    // --- [PRESENTATION]

    public override BoundingBox Bounds => BoundingBox.Union(_model.Bounds, _adopted.Value.Map(static shown => shown.Bounds).IfNone(BoundingBox.Empty));

    internal override Option<WidgetFrame> Frame
        => _adopted.Value.Map(shown => new WidgetFrame(Overlay: shown.Receipt, Revision: _model.Revision));

    public override IO<BoundingBox> BoundsIn(RhinoDoc model, Guid viewport)
        => _mount.ValueIO.Bind(mount => mount.Filter(held => held.Value.Model == model.RuntimeSerialNumber)
                .Traverse(held => held.Value.Widget.BoundsIn(viewport)).As())
            .Map(box => box.Flatten().Fold(_model.BoundsIn(model), BoundingBox.Union));

    public override IO<bool> IsPresented(ObjectSolutionState state, uint model, Guid viewport, WidgetPreview preview)
        => _adopted.ValueIO.Bind(adopted => adopted
            .Filter(shown => ReferenceEquals(shown.State, state) && shown.Scene.Display == preview && shown.Scene.Model.ForAll(model.Equals))
            .Match(
                Some: shown => shown.Receipt.Match(
                    Some: receipt => receipt.PresentationIn(viewport).Map(static observed => observed.IfNone(noneValue: false)),
                    None: static () => IO.pure(value: true)),
                None: static () => IO.pure(value: false)));

    protected override IO<Unit> Reconciled(Document graph, ObjectSolutionState state, WidgetPreview preview)
        => from next in IO.lift(() => new Scene(state.Data, preview, Model(state.Data).Filter(_ => preview.Visible)))
           from prior in _adopted.ValueIO
           from adopted in prior.Filter(shown => shown.Scene == next).Match(
               Some: shown => IO.pure(shown with { State = state }),
               None: () => Adopted(next, state))
           from published in Live(graph, state) ? _adopted.SwapIO(_ => Some(adopted)).Map(unit) : Detached
           select unit;

    private IO<Adoption> Adopted(Scene next, ObjectSolutionState state)
        => from model in IO.lift(() => next.Model.Bind(RhinoDoc.Live))
           let rows = model.ToSeq().Bind(_ => toSeq(Solved(next.Result).Index())
               .Filter(row => row.Item.Output.ForAll(next.Display.Displayed.Contains) && !next.Display.Rules.DoesHide(row.Item.Meta))).Strict()
           let widgets = toMap(rows.Choose(row => row.Item.Preview is Widget widget
               ? Some((row.Index, (widget, next.Display.Marks(row.Item.Meta, row.Item.Output.Bind(next.Display.Overrides.Find))))) : None))
           from staged in _drawing.SwapIO(_ => widgets.IsEmpty ? None : Some(new Drawing(widgets, next.Display, rows.Choose(static row => row.Item.Playback).Head)))
           let holds = model.ToSeq().Bind(document => rows.Choose(row => row.Item.Preview is Func<RhinoDoc, IO<Unit>> hold
               ? Some((Key: (document.RuntimeSerialNumber, row.Index), Hold: hold)) : None)).Strict()
           let active = toHashSet(holds.Map(static row => row.Key))
           from opened in model.ToSeq().Bind(document => holds
               .Filter(row => !_held.Value.Find(row.Key).Exists(held => held.Value == row.Hold))
               .Map(row => Scopes.Replace(_held, row.Key, row.Hold(document).Map(_ => row.Hold)).Map(unit))).RunEvery()
           from surfaces in IO.lift(() => Surfaces(next))
           from shaded in model.Filter(_ => !surfaces.IsEmpty).Match(Some: document => _model.Show(document, surfaces), None: () => _model.Clear)
           from receipt in model.Filter(_ => !widgets.IsEmpty).Traverse(Mounted).As()
           from retired in when(receipt.IsNone, Scopes.Clear(_mount)).As()
           from released in Scopes.Clear(_held, (key, _) => !active.Contains(key))
           from bounds in _mount.Value.Traverse(static held => held.Value.Widget.Bounds).As()
           select new Adoption(next, state, receipt, bounds.IfNone(BoundingBox.Empty));

    private IO<WidgetPresentation> Mounted(RhinoDoc model)
        => _mount.Value.Filter(held => held.Value.Model == model.RuntimeSerialNumber).Match(
            Some: static mount => mount.Value.Widget.Refreshed,
            None: () => Scopes.Replace(_mount, s_definition.Show(new WidgetSource<Drawing>.State(
                StateSource.Of<Drawing>(_drawing.ValueIO.Map(static held => held.ToSeq()), Source.empty<Unit>(), static _ => unitIO),
                new WidgetHost.Overlay { Document = Some(model), Owner = Some(Owner.InstanceId) }) {
                Presence = _drawing.ValueIO.Map(static held => held.Map(static drawing => WidgetPresence.Shown with { Project = drawing.Projected }).IfNone(WidgetPresence.Shown)),
                Playback = _drawing.ValueIO.Map(static held => held.Bind(static drawing => drawing.Playback)),
                Follows = true,
            }).Map(shown => (Model: model.RuntimeSerialNumber, Widget: shown))).Bind(static mount => mount.Widget.Presentation));

    // --- [LIFECYCLE]

    public override IO<Unit> Closing(uint model)
        => _adopted.ValueIO.Bind(adopted => when(adopted.Exists(shown => shown.Scene.Model == Some(model)), Detached).As());

    public override IO<Unit> Detached
        => ((_adopted.SwapIO(static _ => None) >> _drawing.SwapIO(static _ => None)).Map(unit)
            >> Scopes.Clear(_mount).Ensuring(Scopes.Clear(_held, static (_, _) => true)).Ensuring(_model.Clear)).Uninterrupted;
}
