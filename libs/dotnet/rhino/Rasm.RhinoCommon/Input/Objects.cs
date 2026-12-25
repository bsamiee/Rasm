using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum SelectionScope { None = 0, SubObjects = 1, Groups = 1 << 1, References = 1 << 2, Locked = 1 << 3, Grips = 1 << 4, InactiveDetails = 1 << 5, BottomObject = 1 << 6 }

public closed record SelectionEnd {
    public sealed record OnEnter : SelectionEnd;

    public sealed record AtMinimum : SelectionEnd;

    public sealed record AtCount(int Maximum) : SelectionEnd;
}

public sealed record ObjectRequest(ObjectType Geometry) : Request<Seq<ObjRef>> {
    private static readonly Seq<(SelectionScope Scope, Action<GetObject, bool> Set)> s_scopes = [
        (SelectionScope.SubObjects, static (getter, on) => getter.SubObjectSelect = on),
        (SelectionScope.Groups, static (getter, on) => getter.GroupSelect = on),
        (SelectionScope.References, static (getter, on) => getter.ReferenceObjectSelect = on),
        (SelectionScope.Locked, static (getter, on) => getter.LockedObjectSelect = on),
        (SelectionScope.Grips, static (getter, on) => getter.EnableIgnoreGrips(!on)),
        (SelectionScope.InactiveDetails, static (getter, on) => getter.InactiveDetailPickEnabled = on),
        (SelectionScope.BottomObject, static (getter, on) => getter.BottomObjectPreference = on),
    ];

    public GeometryAttributeFilter Attributes { get; init; }
    public Option<GetObjectGeometryFilter> Filter { get; init; }
    public Option<int> Minimum { get; init; } = 1;
    public SelectionEnd End { get; init; } = new SelectionEnd.AtCount(1);
    public Option<SelectionScope> Scope { get; init; }
    public Option<bool> PreSelect { get; init; }
    public Option<bool> IgnoreUnacceptablePreselectedObjects { get; init; }
    public Option<bool> PostSelect { get; init; }
    public Option<bool> OneByOnePostSelect { get; init; }
    public Option<bool> DeselectAllBeforePostSelect { get; init; }
    public Option<bool> SelPrevious { get; init; }
    public Option<bool> PressEnterWhenDonePrompt { get; init; }
    public Option<string> EnterPrompt { get; init; }
    public Option<bool> Highlight { get; init; }
    public Option<bool> UnselectObjectsOnExit { get; init; }
    public Option<bool> ProxyBrepFromSubD { get; init; }
    public Option<bool> AlreadySelectedObjectSelect { get; init; }
    public Option<bool> ClearObjectsOnEntry { get; init; }
    public Option<bool> ChooseOneQuestion { get; init; }
    public bool HoldsPreselectedObjects { get; init; }
    public bool IgnoresHistoryDependents { get; init; }
    public bool TimesOutAtOnce { get; init; }

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<Seq<ObjRef>, IO<T>> answered)
        => IO.env.Bind(scope => Selected(doc, asked, getter =>
            Scopes.Acquired(Calls.Many(getter.Objects, minimum: Minimum.IfNone(0))).Scoped(Some(scope)).Bind(answered)));

    internal IO<T> Selected<T>(RhinoDoc doc, Asked<T> asked, Func<GetObject, IO<T>> selected)
        => IO.lift(Counts).Bind(range => asked.Run(doc, static () => new GetObject(),
            (getter, _) => Read(getter, range), getter => [new Route<T>(GetResult.Object, selected(getter))]));

    private Fin<(int Minimum, int Maximum)> Counts {
        get {
            int minimum = Minimum.IfNone(0);
            return End switch {
                _ when minimum < 0 => Fault.Of(RhinoReason.OutOfRange, minimum),
                SelectionEnd.OnEnter => (minimum, 0),
                SelectionEnd.AtMinimum => (minimum, -1),
                SelectionEnd.AtCount { Maximum: var maximum } when maximum > 0 && maximum >= minimum => (minimum, maximum),
                SelectionEnd.AtCount { Maximum: var maximum } => Fault.Of(RhinoReason.OutOfRange, (minimum, maximum)),
            };
        }
    }

    private IO<GetResult> Read(GetObject getter, (int Minimum, int Maximum) range)
        => from configured in IO.lift(() => Configure(getter))
           let flags = (IgnoresHistoryDependents ? rhino_guide_flags.ignores_history_dependents : rhino_guide_flags.none)
               | (TimesOutAtOnce ? rhino_guide_flags.immediate_timeout : rhino_guide_flags.none)
           from guided in when(flags is not rhino_guide_flags.none, IO.lift(() => Guide.Guided(getter, new rhino_getter_guide {
               flags = flags,
               kind = rhino_getter_kind.@object,
           }))).As()
           from result in IO.lift(() => getter.GetMultiple(range.Minimum, range.Maximum) switch {
               GetResult.Object when HoldsPreselectedObjects && getter.ObjectsWerePreselected => Held(getter, range),
               var got => got,
           })
           select result;

    private static GetResult Held(GetObject getter, (int Minimum, int Maximum) range) {
        getter.EnablePreSelect(enable: false, ignoreUnacceptablePreselectedObjects: true);
        getter.EnableClearObjectsOnEntry(enable: false);
        getter.EnableUnselectObjectsOnExit(enable: false);
        getter.DeselectAllBeforePostSelect = false;
        return getter.GetMultiple(range.Minimum, range.Maximum);
    }

    private void Configure(GetObject getter) {
        getter.GeometryFilter = Geometry;
        getter.GeometryAttributeFilter = Attributes;
        getter.AcceptEnterWhenDone(End is SelectionEnd.OnEnter);
        Filter.Iter(getter.SetCustomGeometryFilter);
        Conversions.Present(PreSelect.IsSome || IgnoreUnacceptablePreselectedObjects.IsSome, unit)
            .Iter(_ => getter.EnablePreSelect(
                enable: PreSelect.IfNone(noneValue: true), ignoreUnacceptablePreselectedObjects: IgnoreUnacceptablePreselectedObjects.IfNone(noneValue: true)));
        PostSelect.Iter(getter.EnablePostSelect);
        OneByOnePostSelect.Iter(held => getter.OneByOnePostSelect = held);
        DeselectAllBeforePostSelect.Iter(held => getter.DeselectAllBeforePostSelect = held);
        SelPrevious.Iter(getter.EnableSelPrevious);
        EnterPrompt.Iter(prompt => getter.SetPressEnterWhenDonePrompt(LocalText.Of(prompt).Local));
        PressEnterWhenDonePrompt.Iter(getter.EnablePressEnterWhenDonePrompt);
        Scope.Iter(scope => s_scopes.Iter(row => row.Set(getter, scope.HasFlag(row.Scope))));
        Highlight.Iter(getter.EnableHighlight);
        UnselectObjectsOnExit.Iter(getter.EnableUnselectObjectsOnExit);
        ProxyBrepFromSubD.Iter(held => getter.ProxyBrepFromSubD = held);
        AlreadySelectedObjectSelect.Iter(held => getter.AlreadySelectedObjectSelect = held);
        ChooseOneQuestion.Iter(held => getter.ChooseOneQuestion = held);
        ClearObjectsOnEntry.Iter(getter.EnableClearObjectsOnEntry);
    }
}

public sealed record GripRequest : Request<Seq<GripObject>> {
    public bool Several { get; init; }

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<Seq<GripObject>, IO<T>> answered)
        => asked.Closed(doc,
            Several
                ? IO.lift(() => (RhinoGet.GetGrips(out GripObject[] grips, asked.Shown), Conversions.Rows(grips)))
                : IO.lift(() => (RhinoGet.GetGrip(out GripObject grip, asked.Shown), Optional(grip).ToSeq())),
            answered);
}

public closed record MovedObjects {
    public sealed record Listed(TransformObjectList Of) : MovedObjects;

    public sealed record Referenced(Seq<ObjRef> Of) : MovedObjects {
        public bool Feedback { get; init; } = true;
    }

    internal IO<TransformObjectList> Filled
        => this switch {
            Listed { Of: var list } => IO.pure(list),
            Referenced { Of: var references, Feedback: var feedback } => Scopes.Acquired(IO.lift(() => new TransformObjectList { DisplayFeedbackEnabled = feedback }))
                .Bind(list => IO.lift(() => references.Iter(list.Add)).Map(_ => list)),
        };
}

public sealed record MovedObjectsRequest(ObjectRequest Objects) : Request<TransformObjectList> {
    public bool Grips { get; init; }
    public bool Feedback { get; init; } = true;

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<TransformObjectList, IO<T>> answered)
        => IO.env.Bind(scope => Objects.Selected(doc, asked, getter => Filled(getter, scope).Bind(answered)));

    private IO<TransformObjectList> Filled(GetObject getter, EnvIO scope)
        => from list in Scopes.Acquired(IO.lift(() => new TransformObjectList { DisplayFeedbackEnabled = Feedback })).Scoped(Some(scope))
           from added in Calls.Accepted(() => list.AddObjects(getter, Grips) > 0)
           select list;
}
