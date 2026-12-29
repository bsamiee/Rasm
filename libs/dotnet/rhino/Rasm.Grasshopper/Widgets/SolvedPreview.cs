using System.Runtime.CompilerServices;
using Grasshopper2.Components;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Editing;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class SolvedPreview(Component owner) : WidgetInstances(owner) {
    private sealed record Scene(SolutionData Result, WidgetPreview Display, Option<uint> Model, Seq<IParameter> Outputs);

    private sealed record Adoption(Scene Scene, ObjectSolutionState State, Option<WidgetPresentation> Receipt, BoundingBox Bounds);

    private sealed record Drawing(Seq<(IterationPreview Solve, WidgetMarks Marks)> Rows, WidgetPreview Display, WidgetMarks Unmarked) {
        internal static Drawing Of(Scene scene)
            => new(scene.Model.IsNone ? [] : Solved(scene.Result).Map(row =>
                    (row, scene.Display.Marks(row.Meta, row.Output.Bind(output => scene.Display.Overrides.Find(output))))).Strict(),
                scene.Display, scene.Display.Marks(MetaData.Empty, None));

        internal bool HasWidgets => Rows.Exists(static row => row.Solve.Preview is Widget);

        internal Widget Shown
            => Monoid.combine(Rows.Choose(static (index, row) => row.Solve.Preview is Widget widget ? Some(widget.In(new Key.Ordinal((uint)index))) : None));

        internal Seq<(int Index, IterationPreview Solve, Func<RhinoDoc, IO<Unit>> Hold)> Holds
            => Rows.Choose(static (index, row) => !row.Marks.Hidden && row.Solve.Preview is Func<RhinoDoc, IO<Unit>> hold ? Some((index, row.Solve, hold)) : None).Strict();

        internal Widget Projected(Widget widget, Tolerances tolerances)
            => Display.Project(widget, tolerances.Absolute, WidgetStyleSheet.Empty, part => part.HoverInstance.Bind(RowOf).Bind(index => Rows.At(index)).Map(static row => row.Marks).IfNone(Unmarked));

        private static Option<int> RowOf(Key occurrence)
            => occurrence switch {
                Key.Ordinal { Index: var index } => Some((int)index),
                Key.Path { Segments: [Key.Ordinal { Index: var index }, ..] } => Some((int)index),
                Key.Path or Key.Named or Key.Position or Key.Slot => None,
            };
    }

    private static readonly WidgetDefinition<Drawing> s_definition = new(static state => state.Value.Shown);

    private readonly ModelDrawing _model = new();
    private readonly ConditionalWeakTable<SolutionData, Lazy<Seq<(Guid Output, MetaData Meta, PlacedShape Shape, bool Raised)>>> _shapes = [];

    private readonly Atom<Option<Drawing>> _drawing = Atom(Option<Drawing>.None);
    private readonly Atom<Option<Adoption>> _adopted = Atom(Option<Adoption>.None);
    private readonly Ref<HashMap<uint, Owned<ShownWidget>>> _mounts = Ref(HashMap<uint, Owned<ShownWidget>>());
    private readonly Ref<HashMap<int, Owned<IterationPreview>>> _held = Ref(HashMap<int, Owned<IterationPreview>>());

    // --- [SOLUTION]

    private static Seq<IterationPreview> Solved(SolutionData result)
        => result.CustomData.Get(nameof(IterationPreview), out Seq<IterationPreview> rows) ? rows : [];

    private Seq<(Guid Output, MetaData Meta, PlacedShape Shape, bool Raised)> Shapes(SolutionData result)
        => _shapes.GetValue(result, solved => new(() => {
            Seq<(Guid Output, MetaData Meta, PlacedShape Shape, bool Raised)> stated = Solved(solved).Bind(static row => row.Preview is Seq<ModelPart> parts
                ? PlacedShape.Of(parts).Map(shape => (row.Output.IfNone(Guid.Empty), row.Meta, shape, true)) : []).Strict();
            HashSet<Guid> replaced = toHashSet(stated.Map(static row => row.Output));
            return stated + (from output in toSeq(Owner.Parameters.Outputs).Filter(output => !replaced.Contains(output.InstanceId) && output is IDeclaredParameter { Shades: true }).Strict()
                             from declared in Optional(output.TypeAssistantWeak as IModelParts).ToSeq()
                             from tree in Optional(solved.Tree(output.InstanceId)).ToSeq()
                             from pear in toSeq(tree.NonNullPears)
                             from shape in PlacedShape.Of(declared.PartsOf(pear))
                             select (Output: output.InstanceId, pear.Meta, Shape: shape, Raised: false)).Strict();
        })).Value;

    private Seq<MaterialSurfaces> Surfaces(Scene scene) {
        HashSet<Guid> hidden = toHashSet(toSeq(Owner.Parameters.Outputs).Filter(output => !scene.Outputs.Exists(shown => ReferenceEquals(shown, output))).Map(static output => output.InstanceId));
        return scene.Model.IsNone || !scene.Display.Meshes ? []
            : MaterialSurfaces.Of(Shapes(scene.Result).Filter(row => !hidden.Contains(row.Output))
                .Map(row => (row.Shape, row.Output, row.Raised, Shown: !scene.Display.Rules.DoesHide(row.Meta))).Strict());
    }

    internal override Unit Drawn(SolutionData result, DisplayBag bag, CancellationToken token) {
        _ = Shapes(result).TakeWhile(_ => !token.IsCancellationRequested).Filter(static row => row.Raised).Iter(row => row.Shape.Drawn(row.Meta, bag, shaded: true));
        return Solved(result).Choose(static row => row.Preview is Action<DisplayBag, CancellationToken> draw ? Some(draw) : None)
            .TakeWhile(_ => !token.IsCancellationRequested).Iter(draw => draw(bag, token));
    }

    // --- [PRESENTATION]

    public override BoundingBox Bounds => BoundingBox.Union(_model.Bounds, _adopted.Value.Map(static shown => shown.Bounds).IfNone(BoundingBox.Empty));

    public override IO<BoundingBox> BoundsIn(RhinoDoc model, Guid viewport)
        => _mounts.ValueIO.Bind(mounts => Calls.Each(mounts.Find(model.RuntimeSerialNumber).ToSeq().Map(mount => mount.Value.BoundsIn(viewport))))
            .Map(boxes => boxes.Somes().Fold(_model.BoundsIn(model), BoundingBox.Union));

    internal override Option<HashMap<Key, WidgetPresentation>> Receipts
        => _adopted.Value.Map(static shown => toHashMap(shown.Receipt.ToSeq().Map(static receipt => ((Key)new Key.Named(nameof(SolvedPreview)), receipt))));

    public override IO<bool> IsPresented(ObjectSolutionState state, uint model, Guid viewport, WidgetPreview preview)
        => _adopted.ValueIO.Bind(adopted => adopted
            .Filter(shown => ReferenceEquals(shown.State, state) && shown.Scene.Display == preview && shown.Scene.Model.ForAll(model.Equals))
            .Match(
                Some: shown => shown.Receipt.Match(
                    Some: receipt => receipt.PresentationIn(viewport).Map(static observed => observed.IfNone(noneValue: false)),
                    None: static () => IO.pure(value: true)),
                None: static () => IO.pure(value: false)));

    protected override IO<Unit> Reconciled(Document graph, ObjectSolutionState state, WidgetPreview preview)
        => from next in IO.lift(() => new Scene(state.Data, preview, Model(state.Data).Filter(_ => preview.Visible),
               toSeq(ViewportPreview.DisplayParameters(Owner)).Filter(static parameter => parameter.Kind is Kind.Output).Strict()))
           from prior in _adopted.ValueIO
           from adopted in prior.Filter(shown => shown.Scene == next).Match(
               Some: shown => IO.pure(shown with { State = state }),
               None: () => Adopted(next, state))
           from published in _adopted.SwapIO(_ => Some(adopted))
           select unit;

    private IO<Adoption> Adopted(Scene next, ObjectSolutionState state)
        => from drawing in IO.lift(() => Drawing.Of(next))
           from staged in _drawing.SwapIO(_ => Some(drawing))
           let model = next.Model.Bind(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)))
           let holds = drawing.Holds
           from opened in Calls.Each(model.ToSeq().Bind(document => holds
               .Filter(row => !_held.Value.Find(row.Index).Exists(active => active.Value.Preview is Func<RhinoDoc, IO<Unit>> held && held == row.Hold))
               .Map(row => Scopes.Replace(_held, row.Index, row.Hold(document).Map(_ => row.Solve)))))
           from surfaces in IO.lift(() => Surfaces(next))
           from shaded in model.Filter(_ => !surfaces.IsEmpty).Match(Some: document => _model.Show(document, surfaces), None: () => _model.Clear)
           from receipt in model.Filter(_ => drawing.HasWidgets).Traverse(Mounted).As()
           from retired in Cleared(_mounts, serial => receipt.IsNone || next.Model != Some(serial))
           from released in Cleared(_held, index => !holds.Exists(row => row.Index == index))
           from bounds in Calls.Each(toSeq(_mounts.Value.Values).Map(static mount => mount.Value.Bounds))
           select new Adoption(next, state, receipt, bounds.Fold(BoundingBox.Empty, BoundingBox.Union));

    private IO<WidgetPresentation> Mounted(RhinoDoc model)
        => _mounts.Value.Find(model.RuntimeSerialNumber).Match(
            Some: static mount => mount.Value.Refreshed,
            None: () => Scopes.Replace(_mounts, model.RuntimeSerialNumber, s_definition.Show(new WidgetSource<Drawing>.State(
                StateSource.Of<Drawing>(_drawing.ValueIO.Map(static held => held.ToSeq()), Source.empty<Unit>(), static _ => unitIO),
                new WidgetHost.Overlay { Document = Some(model), Owner = Some(Owner.InstanceId) }) {
                Presence = _drawing.ValueIO.Map(static held => held.Map(static drawing => WidgetPresence.Shown with { Project = drawing.Projected }).IfNone(WidgetPresence.Shown)),
                Playback = _drawing.ValueIO.Map(static held => held.Bind(static drawing => drawing.Rows.Choose(static row => row.Solve.Playback).Head)),
                Follows = true,
            })).Bind(static shown => shown.Presentation));

    // --- [LIFECYCLE]

    internal static IO<Unit> Cleared<TKey, T>(Ref<HashMap<TKey, Owned<T>>> slots, Func<TKey, bool> stale)
        => slots.ValueIO.Bind(held => Calls.Each(toSeq(held.Keys).Filter(stale).Map(key => Scopes.Clear(slots, key)))).Map(unit);

    public override IO<Unit> Closing(uint model)
        => _adopted.ValueIO.Bind(adopted => when(adopted.Exists(shown => shown.Scene.Model == Some(model)), Detached).As());

    public override IO<Unit> Detached
        => ((_adopted.SwapIO(static _ => None) >> _drawing.SwapIO(static _ => None)).Map(unit)
            >> Cleared(_mounts, static _ => true).Ensuring(Cleared(_held, static _ => true)).Ensuring(_model.Clear)).Uninterrupted;
}
