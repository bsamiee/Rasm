using System.Collections.Concurrent;
using Rasm.RhinoCommon.Annotation.Styles;
using Rasm.RhinoCommon.Document.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Geometry.Intersect;
using Rhino.UI.Gumball;

namespace Rasm.RhinoCommon.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<int>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ObjectSelection {
    public static readonly ObjectSelection Unselected = new(0, on: false, persistentSelect: false);
    public static readonly ObjectSelection Selected = new(1, on: true, persistentSelect: false);
    public static readonly ObjectSelection Persistent = new(2, on: true, persistentSelect: true);

    public bool On { get; }

    public bool PersistentSelect { get; }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ObjectModes {
    public static readonly ObjectModes Respected = new(ignores: false);
    public static readonly ObjectModes Ignored = new(ignores: true);

    internal bool Ignores { get; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record PlaneCut {
    public sealed record Curves : PlaneCut;

    public sealed record Slab(double Thickness) : PlaneCut;
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TransformedObjects(Transform Transform, bool ObjectsWillBeCopied, Seq<Guid> ObjectIds, Seq<Guid> GripOwnerIds, int GripCount, Option<uint> Document) {
    public static TransformedObjects Of(RhinoTransformObjectsEventArgs args) {
        Seq<RhinoObject> objects = Conversions.Rows(args.Objects);
        Seq<RhinoObject> owners = Conversions.Rows(args.GripOwners);
        return new(
            args.Transform, args.ObjectsWillBeCopied, objects.Map(static item => item.Id).Strict(), owners.Map(static item => item.Id).Strict(), args.GripCount,
            (objects.Head || owners.Head).Bind(static item => Conversions.Serial(item.Document)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoObjects {

    // --- [EVENTS]

    public static DocumentEvent<TransformedObjects> Transformed { get; } = new(
        "RhinoDoc.BeforeTransformObjects | RhinoDoc.AfterTransformObjects",
        static (delivery, deliver) =>
            from pending in IO.lift(static () => new ConcurrentDictionary<uint, TransformedObjects>())
            from before in Subscriptions.On<RhinoTransformObjectsEventArgs>(static h => RhinoDoc.BeforeTransformObjects += h, static h => RhinoDoc.BeforeTransformObjects -= h)
                .Observe(args => pending[args.TransformEventId] = TransformedObjects.Of(args))
            from after in Subscriptions.On<RhinoAfterTransformObjectsEventArgs>(static h => RhinoDoc.AfterTransformObjects += h, static h => RhinoDoc.AfterTransformObjects -= h)
                .Choose(args => pending.TryRemove(args.TransformEventId, out TransformedObjects? prior) ? Some(prior) : None).Raised(delivery, deliver)
            select unit,
        static args => args.Document);

    // --- [FACTS]

    extension(RhinoObject o) {
        public ObjectSelection Selection => ObjectSelection.Get(o.IsSelected(checkSubObjects: false));

        public Option<GumballFrame> GumballFrame => Conversions.Present(o.TryGetGumballFrame(out GumballFrame frame), frame);

        public Option<GumballFrame> AlignedGumballFrame => Conversions.Present(o.TryGetGumballFrameForCurrentAlignment(out GumballFrame frame), frame);

        public Option<Transform> DynamicTransform => Conversions.Present(o.GetDynamicTransform(out Transform dragged), dragged);

        public Option<bool> Closed {
            get {
                o.ShortDescriptionWithClosedStatus(prepend: false, plural: false, out int status);
                return Some(status).Filter(static closed => closed is not 0).Map(static closed => closed is 2);
            }
        }

        public IO<string> Description()
            => use(static () => new TextLog()).Bind(log => IO.lift(() => {
                o.Description(log);
                return log.ToString();
            })).Bracket();

        // --- [SUBOBJECTS]

        public IO<Unit> SelectSubObjects(Seq<ComponentIndex> components, ObjectSelection selection, bool syncHighlight)
            => IO.lift(() => Products.Each(components, (component, index) => {
                ObjectSelection applied = ObjectSelection.Get(o.SelectSubObject(component, selection.On, syncHighlight, selection.PersistentSelect));
                return Fault.Unless(applied == selection, RhinoReason.Declined, applied, index);
            })).Map(unit);

        public IO<Unit> HighlightSubObjects(Seq<ComponentIndex> components, bool highlight)
            => IO.lift(() => Products.Each(components, (component, index) => Fault.Unless(o.HighlightSubObject(component, highlight) == highlight, RhinoReason.Declined, component, index))).Map(unit);

        // --- [CUTS]

        public IO<Seq<(GeometryBase Geometry, ObjectAttributes Attributes)>> Sections(Tolerances tolerances, Plane plane, string name, PlaneCut kind)
            => from cut in Products.Of(() => kind.Switch(
                (Source: o, Plane: plane, Name: name, tolerances.Absolute),
                curves: static (held, _) => (held.Source.CreateSections(held.Plane, held.Name, held.Absolute, out ObjectAttributes[] rows), rows),
                slab: static (held, slab) => (held.Source.CreateSlices(held.Plane, held.Name, slab.Thickness, held.Absolute, out ObjectAttributes[] rows), rows)))
               from geometry in Products.Acquired(IO.pure(toSeq(cut.Value)))
               from attributes in Products.Acquired(IO.pure(toSeq(cut.Out)))
               select geometry.Zip(attributes, static (shape, style) => (Geometry: shape, Attributes: style)).Strict();
    }

    // --- [INTERFERENCES]

    public static IO<Seq<MeshInterference>> Interferences(Seq<RhinoObject> setA, Seq<RhinoObject> setB, double distance, MeshType meshType, MeshingParameters parameters)
        => IO.lift(() => toSeq(MeshClash.Search(setA, setB, distance, meshType, parameters)).Filter(static found => Conversions.Present(found.IndexA).IsSome).Strict());

    // --- [EDITS]

    public static IO<Seq<Guid>> Edit<TObject, T>(RhinoDoc doc, Seq<TObject> objects, ObjectModes modes, Func<TObject, Seq<Step<T>>> steps) where TObject : RhinoObject where T : GeometryBase
        => Each(objects, steps, (target, edits) => Edited(doc, target.Id, modes, edits));

    public static IO<Unit> Edit<T>(RhinoDoc doc, Guid id, ObjectModes modes, Seq<Step<T>> steps) where T : GeometryBase
        => Edited(doc, id, modes, steps).Bracket().Map(unit).OnUiThread();

    public static IO<TResult> Edit<T, TResult>(RhinoDoc doc, Guid id, ObjectModes modes, Func<T, IO<TResult>> edit) where T : GeometryBase
        => Live<T>(doc, id).Bind(live => Edits.Apply(Replacing<T>(doc, id, modes), live, edit)).Bracket().Map(static edited => edited.Result).OnUiThread();

    internal static IO<T> Withdrawn<T>(RhinoDoc doc, Seq<Guid> placed, Error cause)
        => Products.Each(placed.Rev().Map(id => IO.lift(Fin<Unit> () =>
                Fault.Unless(doc.Objects.FindId(id) is not { } found || doc.Objects.Delete(found, quiet: true, ignoreModes: true), RhinoReason.Declined, id))))
            .MapFail(failed => Error.Many(Seq(cause, failed)))
            .Bind(_ => IO.fail<T>(cause));

    internal static IO<Seq<Guid>> Each<TObject, T>(Seq<TObject> objects, Func<TObject, Seq<Step<T>>> steps, Func<TObject, Seq<Step<T>>, IO<T>> edit) where TObject : RhinoObject where T : class
        => objects.Map(target => (Target: target, Steps: steps(target))).Filter(static row => !row.Steps.IsEmpty)
            .Map((row, index) => edit(row.Target, row.Steps).Bracket().Map(_ => row.Target.Id).MapFail(error => Fault.Of(RhinoReason.Declined, row.Target.Id, index, error)))
            .MapM(static edit => edit).OnUiThread();

    private static IO<T> Edited<T>(RhinoDoc doc, Guid id, ObjectModes modes, Seq<Step<T>> steps) where T : GeometryBase
        => Live<T>(doc, id).Bind(live => Edits.Changed(Replacing<T>(doc, id, modes), live, steps));

    private static IO<T> Live<T>(RhinoDoc doc, Guid id) where T : GeometryBase
        => IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id).Bind(static found => Conversions.Cast<T>(found.Geometry)));

    private static Stage<T> Replacing<T>(RhinoDoc doc, Guid id, ObjectModes modes) where T : GeometryBase {
        Stage<T> geometry = Stage.Geometry<T>();
        return new(
            Copy: live => live is AnnotationBase annotation
                ? DimensionStyles.Parent(doc, annotation).Bind(parent => Products.Copied(live, staged => _ = staged is AnnotationBase copy ? copy.ParentDimensionStyle = parent : null))
                : geometry.Copy(live),
            Unchanged: static (live, staged) => GeometryBase.GeometryEquals(live, staged) && Edits.Archived<GeometryBase>(static held => held.Duplicate())(live, staged),
            Commit: (live, staged) =>
                (staged is AnnotationBase text ? when(text.TextIsWrapped, IO.lift(text.WrapText)).As() : geometry.Commit(live, staged).Map(unit))
                >> Products.Accepted(() => staged is Light light ? doc.Lights.Modify(id, light) : doc.Objects.Replace(id, staged, modes.Ignores)).Map(_ => live));
    }
}
