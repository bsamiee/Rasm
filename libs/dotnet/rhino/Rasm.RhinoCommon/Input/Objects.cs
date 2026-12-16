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

// --- [MODELS] --------------------------------------------------------------------------

public closed record SelectionEnd {
    public sealed record OnEnter : SelectionEnd;

    public sealed record AtMinimum : SelectionEnd;

    public sealed record AtCount(int Maximum) : SelectionEnd;
}

public sealed record PreSelection(Option<bool> Enabled = default, Option<bool> IgnoresUnacceptable = default);

public sealed record PostSelection(
    Option<bool> Enabled = default, Option<bool> OneByOne = default, Option<bool> DeselectsFirst = default, Option<bool> Previous = default, Option<string> EnterPrompt = default);

public sealed record SelectionResult(
    Option<bool> Highlights = default, Option<bool> StaysSelected = default, Option<bool> ProxyBrepFromSubD = default, Option<bool> AlreadySelected = default,
    Option<bool> ClearsOnEntry = default);

public sealed record ObjectRequest(ObjectType Geometry) : Request<Seq<ObjRef>> {
    public GeometryAttributeFilter Attributes { get; init; }
    public Option<Func<RhinoObject, GeometryBase, ComponentIndex, bool>> Filter { get; init; }
    public Option<int> Minimum { get; init; } = 1;
    public SelectionEnd End { get; init; } = new SelectionEnd.AtCount(1);
    public PreSelection PreSelection { get; init; } = new();
    public PostSelection PostSelection { get; init; } = new();
    public Option<SelectionScope> Scope { get; init; }
    public SelectionResult Result { get; init; } = new();
    public Option<bool> AsksBetweenOverlaps { get; init; }
    public Seq<ObjRef> Picked { get; init; }
    public bool IgnoresHistoryDependents { get; init; }
    public bool TimesOutAtOnce { get; init; }

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<Seq<ObjRef>, IO<T>> answered)
        => Selected(doc, asked, getter => Products.Acquired(Products.Many(() => getter.Objects())).Bind(answered));

    internal IO<T> Selected<T>(RhinoDoc doc, Asked<T> asked, Func<GetObject, IO<T>> selected)
        => asked.Run(
            doc,
            static () => new GetObject(),
            (getter, _) =>
                from set in IO.lift(() => Settings.Iter(setting => setting(getter)))
                from guided in when(IgnoresHistoryDependents || TimesOutAtOnce, IO.lift(() => Guide.Guided(getter, new rasm_rhino_getter_guide {
                    flags = (IgnoresHistoryDependents ? rasm_rhino_guide_flags.ignores_history_dependents : rasm_rhino_guide_flags.none)
                        | (TimesOutAtOnce ? rasm_rhino_guide_flags.immediate_timeout : rasm_rhino_guide_flags.none),
                    kind = rasm_rhino_getter_kind.@object,
                }))).As()
                from result in IO.lift(() => getter.GetMultiple(
                    Minimum.IfNone(0),
                    End switch {
                        SelectionEnd.OnEnter => 0,
                        SelectionEnd.AtMinimum => -1,
                        SelectionEnd.AtCount { Maximum: var maximum } => maximum,
                    }))
                select result,
            getter => [new Route<T>(GetResult.Object, selected(getter))]);

    private static readonly Seq<(SelectionScope Scope, Action<GetObject, bool> Set)> s_scopes = [
        (SelectionScope.SubObjects, static (getter, on) => getter.SubObjectSelect = on),
        (SelectionScope.Groups, static (getter, on) => getter.GroupSelect = on),
        (SelectionScope.References, static (getter, on) => getter.ReferenceObjectSelect = on),
        (SelectionScope.Locked, static (getter, on) => getter.LockedObjectSelect = on),
        (SelectionScope.Grips, static (getter, on) => getter.EnableIgnoreGrips(!on)),
        (SelectionScope.InactiveDetails, static (getter, on) => getter.InactiveDetailPickEnabled = on),
        (SelectionScope.BottomObject, static (getter, on) => getter.BottomObjectPreference = on),
    ];

    private Seq<Action<GetObject>> Settings
        => [
            getter => getter.GeometryFilter = Geometry,
            getter => getter.GeometryAttributeFilter = Attributes,
            getter => Filter.Iter(filter => getter.SetCustomGeometryFilter(new GetObjectGeometryFilter(filter))),
            getter => getter.AcceptEnterWhenDone(End is SelectionEnd.OnEnter),
            getter => Conversions.Present(PreSelection.Enabled.IsSome || PreSelection.IgnoresUnacceptable.IsSome, PreSelection)
                .Iter(held => getter.EnablePreSelect(held.Enabled.IfNone(noneValue: true), held.IgnoresUnacceptable.IfNone(noneValue: true))),
            getter => PostSelection.Enabled.Iter(getter.EnablePostSelect),
            getter => PostSelection.OneByOne.Iter(held => getter.OneByOnePostSelect = held),
            getter => PostSelection.DeselectsFirst.Iter(held => getter.DeselectAllBeforePostSelect = held),
            getter => PostSelection.Previous.Iter(getter.EnableSelPrevious),
            getter => PostSelection.EnterPrompt.Iter(prompt => getter.SetPressEnterWhenDonePrompt(LocalText.Of(prompt).Local)),
            getter => Scope.Iter(scope => s_scopes.Iter(row => row.Set(getter, scope.HasFlag(row.Scope)))),
            getter => Result.Highlights.Iter(getter.EnableHighlight),
            getter => Result.StaysSelected.Iter(stays => getter.EnableUnselectObjectsOnExit(!stays)),
            getter => Result.ProxyBrepFromSubD.Iter(held => getter.ProxyBrepFromSubD = held),
            getter => Result.AlreadySelected.Iter(held => getter.AlreadySelectedObjectSelect = held),
            getter => Result.ClearsOnEntry.Iter(getter.EnableClearObjectsOnEntry),
            getter => AsksBetweenOverlaps.Iter(held => getter.ChooseOneQuestion = held),
            getter => Picked.Iter(getter.AppendToPickList),
        ];
}

public sealed record GripRequest : Request<Seq<GripObject>> {
    public bool Several { get; init; }

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<Seq<GripObject>, IO<T>> answered)
        => Several
            ? asked.Closed(IO.lift(() => (RhinoGet.GetGrips(out GripObject[] grips, asked.Shown), Conversions.Rows(grips))), answered)
            : asked.Closed(IO.lift(() => (RhinoGet.GetGrip(out GripObject grip, asked.Shown), Optional(grip).ToSeq())), answered);
}

public closed record MovedObjects {
    public sealed record Listed(TransformObjectList Of) : MovedObjects;

    public sealed record Referenced(Seq<ObjRef> Of) : MovedObjects {
        public bool Feedback { get; init; } = true;
    }

    internal IO<TransformObjectList> Filled
        => this switch {
            Listed { Of: var list } => IO.pure(list),
            Referenced { Of: var references, Feedback: var feedback } => Products.Acquired(IO.lift(() => new TransformObjectList { DisplayFeedbackEnabled = feedback }))
                .Bind(list => IO.lift(() => references.Iter(list.Add)).Map(_ => list)),
        };
}

public sealed record MovedObjectsRequest(ObjectRequest Objects) : Request<TransformObjectList> {
    public bool Grips { get; init; }
    public bool Feedback { get; init; } = true;

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<TransformObjectList, IO<T>> answered)
        => Objects.Selected(doc, asked, getter =>
            (from list in use(() => new TransformObjectList { DisplayFeedbackEnabled = Feedback })
             from added in Products.Accepted(() => list.AddObjects(getter, Grips) > 0)
             from answer in answered(list)
             select answer).Bracket());
}
