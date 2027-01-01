using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.PlugIns.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum SelectionScope { None = 0, SubObjects = 1, Groups = 1 << 1, References = 1 << 2, Locked = 1 << 3, Grips = 1 << 4, InactiveDetails = 1 << 5, BottomObject = 1 << 6 }

public sealed record ObjectRequest(ObjectType Geometry) : Request<Seq<ObjRef>> {
    public GeometryAttributeFilter Attributes { get; init; }
    public Option<GetObjectGeometryFilter> Filter { get; init; }
    public int Minimum { get; init; } = 1;
    public Option<int> Maximum { get; init; } = 1;
    public bool EndsAtMinimum { get; init; }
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
    public bool ChooseFirstCandidateWithoutAsking { get; init; }
    public bool HoldsPreselectedObjects { get; init; }
    public bool IgnoresHistoryDependents { get; init; }
    public bool TimesOutAtOnce { get; init; }

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<Seq<ObjRef>, IO<T>> answered)
        => Selected(doc, prompt, getter => Scopes.Acquired(Calls.Many(getter.Objects, minimum: Minimum)).Bind(answered));

    public Request<Seq<PickCapture>> Captured() => new Selection<Seq<PickCapture>>(this, static getter => IO.lift(() => Picks.Captured(getter)));

    public Request<TransformObjectList> AsTransformList(bool grips = false, bool feedback = true)
        => new Selection<TransformObjectList>(this, getter =>
            from list in Scopes.Acquired(IO.lift(() => new TransformObjectList { DisplayFeedbackEnabled = feedback }))
            from added in Calls.Accepted(() => list.AddObjects(getter, grips) > 0)
            select list);

    internal IO<T> Selected<T>(RhinoDoc doc, Prompt<T> prompt, Func<GetObject, IO<T>> selected)
        => IO.lift(() => Fault.Unless(Minimum >= 0 && (EndsAtMinimum || Maximum.ForAll(most => most > 0 && most >= Minimum)), RhinoReason.OutOfRange, (Minimum, Maximum)))
            .Bind(_ => prompt.Run(doc, static () => new GetObject(), (getter, fail) => Read(getter, prompt.Reopened, fail), getter => [(GetResult.Object, selected(getter))]));

    private IO<GetResult> Read(GetObject getter, bool reopened, Func<Error, IO<Unit>> fail)
        => from configured in IO.lift(() => Configure(getter, reopened, fail))
           let flags = (IgnoresHistoryDependents ? rhino_getter_flags.ignores_history_dependents : rhino_getter_flags.none)
               | (TimesOutAtOnce ? rhino_getter_flags.immediate_timeout : rhino_getter_flags.none)
           let most = EndsAtMinimum ? -1 : Maximum.IfNone(0)
           from timed in when(flags is not rhino_getter_flags.none, IO.lift(() => Guide.Configured(getter, new rhino_getter_settings { flags = flags }))).As()
           from result in IO.lift(() => {
               using IDisposable? choice = ChooseFirstCandidateWithoutAsking ? GetObject.ChooseFirstCandidateWithoutAsking() : null;
               return getter.GetMultiple(Minimum, most) switch {
                   GetResult.Object when HoldsPreselectedObjects && getter.ObjectsWerePreselected => Held(),
                   var got => got,
               };

               GetResult Held() {
                   getter.EnablePreSelect(enable: false, ignoreUnacceptablePreselectedObjects: true);
                   getter.EnableClearObjectsOnEntry(enable: false);
                   getter.EnableUnselectObjectsOnExit(enable: false);
                   getter.DeselectAllBeforePostSelect = false;
                   return getter.GetMultiple(Minimum, most);
               }
           })
           select result;

    private void Configure(GetObject getter, bool reopened, Func<Error, IO<Unit>> fail) {
        getter.GeometryFilter = Geometry;
        getter.GeometryAttributeFilter = Attributes;
        getter.AcceptEnterWhenDone(!EndsAtMinimum && Maximum.IsNone);
        Filter.Iter(filter => getter.SetCustomGeometryFilter((item, geometry, part) =>
            Try.lift(() => filter(item, geometry, part)).Run().IfFail(error =>
                Session.Joined(fail(error)).IfFail(static fault => Session.Failed(fault)).Return(anything: false))));
        Conversions.Present(reopened || PreSelect.IsSome || IgnoreUnacceptablePreselectedObjects.IsSome, unit)
            .Iter(_ => getter.EnablePreSelect(enable: !reopened && PreSelect.IfNone(noneValue: true),
                ignoreUnacceptablePreselectedObjects: IgnoreUnacceptablePreselectedObjects.IfNone(noneValue: true)));
        PostSelect.Iter(getter.EnablePostSelect);
        OneByOnePostSelect.Iter(held => getter.OneByOnePostSelect = held);
        DeselectAllBeforePostSelect.Iter(held => getter.DeselectAllBeforePostSelect = held);
        SelPrevious.Iter(getter.EnableSelPrevious);
        EnterPrompt.Iter(prompt => getter.SetPressEnterWhenDonePrompt(LocalText.Of(prompt).Local));
        PressEnterWhenDonePrompt.Iter(getter.EnablePressEnterWhenDonePrompt);
        Scope.Iter(scope => {
            getter.SubObjectSelect = scope.HasFlag(SelectionScope.SubObjects);
            getter.GroupSelect = scope.HasFlag(SelectionScope.Groups);
            getter.ReferenceObjectSelect = scope.HasFlag(SelectionScope.References);
            getter.LockedObjectSelect = scope.HasFlag(SelectionScope.Locked);
            getter.EnableIgnoreGrips(!scope.HasFlag(SelectionScope.Grips));
            getter.InactiveDetailPickEnabled = scope.HasFlag(SelectionScope.InactiveDetails);
            getter.BottomObjectPreference = scope.HasFlag(SelectionScope.BottomObject);
        });
        Highlight.Iter(getter.EnableHighlight);
        UnselectObjectsOnExit.Iter(getter.EnableUnselectObjectsOnExit);
        ProxyBrepFromSubD.Iter(held => getter.ProxyBrepFromSubD = held);
        AlreadySelectedObjectSelect.Iter(held => getter.AlreadySelectedObjectSelect = held);
        ChooseOneQuestion.Iter(held => getter.ChooseOneQuestion = held);
        ClearObjectsOnEntry.Iter(getter.EnableClearObjectsOnEntry);
    }
}

file sealed record Selection<TValue>(ObjectRequest Objects, Func<GetObject, IO<TValue>> Read) : Request<TValue> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<TValue, IO<T>> answered)
        => Objects.Selected(doc, prompt, getter => Read(getter).Bind(answered));
}
