using System.ComponentModel;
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

[Description("Asks for objects, one unless told otherwise. What is left out stays as Rhino has it")]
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
    public int Minimum { get; init; } = 1;

    [Description("How many end the selection. Without it the person goes on until Enter")]
    public Option<int> Maximum { get; init; } = 1;

    [Description("Ends with the pick that reaches Minimum, however many objects that pick brings")]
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
    public bool HoldsPreselectedObjects { get; init; }
    public bool IgnoresHistoryDependents { get; init; }
    public bool TimesOutAtOnce { get; init; }

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<Seq<ObjRef>, IO<T>> answered)
        => IO.env.Bind(scope => Selected(doc, prompt, getter =>
            Scopes.Acquired(Calls.Many(getter.Objects, minimum: Minimum)).Scoped(Some(scope)).Bind(answered)));

    [Description("The same objects as a list Rhino draws while they move, with their grips or whole")]
    public Request<TransformObjectList> AsTransformList(bool grips = false, bool feedback = true) => new TransformListRequest(this, grips, feedback);

    internal IO<T> Selected<T>(RhinoDoc doc, Prompt<T> prompt, Func<GetObject, IO<T>> selected)
        => IO.lift(() => Fault.Unless(Minimum >= 0 && (EndsAtMinimum || Maximum.ForAll(most => most > 0 && most >= Minimum)), RhinoReason.OutOfRange, (Minimum, Maximum)))
            .Bind(_ => prompt.Run(doc, static () => new GetObject(), (getter, _) => Read(getter, reopened: prompt.Reopened), getter => [(GetResult.Object, selected(getter))]));

    private IO<GetResult> Read(GetObject getter, bool reopened)
        => from configured in IO.lift(() => Configure(getter, reopened))
           let flags = (IgnoresHistoryDependents ? rhino_getter_flags.ignores_history_dependents : rhino_getter_flags.none)
               | (TimesOutAtOnce ? rhino_getter_flags.immediate_timeout : rhino_getter_flags.none)
           let most = EndsAtMinimum ? -1 : Maximum.IfNone(0)
           from timed in when(flags is not rhino_getter_flags.none, IO.lift(() => Guide.Configured(getter, new rhino_getter_settings { flags = flags }))).As()
           from result in IO.lift(() => getter.GetMultiple(Minimum, most) switch {
               GetResult.Object when HoldsPreselectedObjects && getter.ObjectsWerePreselected => Held(getter, Minimum, most),
               var got => got,
           })
           select result;

    private static GetResult Held(GetObject getter, int minimum, int maximum) {
        getter.EnablePreSelect(enable: false, ignoreUnacceptablePreselectedObjects: true);
        getter.EnableClearObjectsOnEntry(enable: false);
        getter.EnableUnselectObjectsOnExit(enable: false);
        getter.DeselectAllBeforePostSelect = false;
        return getter.GetMultiple(minimum, maximum);
    }

    private void Configure(GetObject getter, bool reopened) {
        getter.GeometryFilter = Geometry;
        getter.GeometryAttributeFilter = Attributes;
        getter.AcceptEnterWhenDone(!EndsAtMinimum && Maximum.IsNone);
        Filter.Iter(getter.SetCustomGeometryFilter);
        Conversions.Present(reopened || PreSelect.IsSome || IgnoreUnacceptablePreselectedObjects.IsSome, unit)
            .Iter(_ => getter.EnablePreSelect(enable: !reopened && PreSelect.IfNone(noneValue: true),
                ignoreUnacceptablePreselectedObjects: IgnoreUnacceptablePreselectedObjects.IfNone(noneValue: true)));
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

internal sealed record TransformListRequest(ObjectRequest Objects, bool Grips, bool Feedback) : Request<TransformObjectList> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<TransformObjectList, IO<T>> answered)
        => IO.env.Bind(scope => Objects.Selected(doc, prompt, getter =>
            (from list in Scopes.Acquired(IO.lift(() => new TransformObjectList { DisplayFeedbackEnabled = Feedback })).Scoped(Some(scope))
             from added in Calls.Accepted(() => list.AddObjects(getter, Grips) > 0)
             select list).Bind(answered)));
}
