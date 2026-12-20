using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum WidgetNeeds {
    None = 0,
    DocumentObject = 1 << 0,
    UnselectableObject = 1 << 1,
    GripStatus = 1 << 2,
    GripDeletion = 1 << 3,
    GripConstraint = 1 << 4,
    Wheel = 1 << 5,
    Keys = 1 << 6,
    DepthOrder = 1 << 7,
    OneViewport = 1 << 8,
    Output = 1 << 9,
    Cursor = 1 << 10,
    Transition = 1 << 11,
    KernedText = 1 << 12,
    Painting = 1 << 13,
    Metal = 1 << 14,
    SurfacePreview = 1 << 15,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ObjectName(string Singular, string Plural);

public closed record ViewScope {
    public sealed record Every : ViewScope;

    public sealed record Active : ViewScope;

    public sealed record One(ViewportTarget Target) : ViewScope;
}

public sealed record ObjectResponses<TState> where TState : notnull {
    public Option<Func<TState, Transform, Fin<TState>>> Transformed { get; init; }
    public Option<Func<Transform, IO<Unit>>> Transforming { get; init; }
    public Option<Func<TState, Seq<uint>, Fin<TState>>> GripsDeleted { get; init; }
    public Option<Func<Guid, IO<Unit>>> Removed { get; init; }
    public Option<Func<Guid, IO<Unit>>> Detached { get; init; }
    public Option<Func<TState, Fidelity, IO<RhinoObject>>> Replaced { get; init; }
}

public closed record WidgetHost {
    public sealed record Overlay : WidgetHost {
        public Option<RhinoDoc> Document { get; init; }
        public ViewScope View { get; init; } = new ViewScope.Every();
        public Option<Guid> Owner { get; init; }
        public Option<Func<RhinoView, bool>> Viewports { get; init; }
    }

    public sealed record DocumentObject(RhinoDoc Document, ObjectName Name) : WidgetHost {
        public Seq<Guid> Associated { get; init; }
        public bool MovesWithAssociated { get; init; }
        public Option<ObjectAttributes> Attributes { get; init; }
    }

    public sealed record Unselectable(RhinoDoc Document, ObjectName Name) : WidgetHost;

    public sealed record Grips(RhinoDoc Document, Guid Object) : WidgetHost;

    public sealed record Drawn(RhinoDoc Document) : WidgetHost;

    // --- [DOCUMENTS]

    internal Option<RhinoDoc> Held
        => this switch {
            Overlay { Document: var document } => document,
            DocumentObject { Document: var document } => Some(document),
            Unselectable { Document: var document } => Some(document),
            Grips { Document: var document } => Some(document),
            Drawn { Document: var document } => Some(document),
        };

    internal Fin<RhinoDoc> Active => (Held || Optional(RhinoDoc.ActiveDoc)).ToFin(Fault.Of(RhinoReason.Missing, GetType()));

    internal Option<ObjectName> Named
        => this switch {
            DocumentObject { Name: var name } => Some(name),
            Unselectable { Name: var name } => Some(name),
            Overlay or Grips or Drawn => None,
        };

    internal static IO<Seq<ViewportRef>> Resolve(Overlay overlay, RhinoDoc document)
        => Viewports.Resolve(document, overlay.View switch {
            ViewScope.Every => new ViewportSet.Every(ViewTypeFilter.All, Details: true),
            ViewScope.Active => new ViewportSet.One(new ViewportTarget.Active()),
            ViewScope.One { Target: var target } => new ViewportSet.One(target),
        }).Map(views => views.Filter(view => overlay.Viewports.ForAll(shows => shows(view.View))).Strict());

    // --- [NEEDS]

    internal WidgetNeeds Needs(Widget widget, bool deletesGrips) {
        Seq<WidgetStyle> styles = widget.Styles(WidgetStyleSheet.Empty).Strict();
        return Seq(
                (this is DocumentObject, WidgetNeeds.DocumentObject),
                (this is Unselectable, WidgetNeeds.UnselectableObject),
                (this is Grips, WidgetNeeds.GripStatus),
                (this is Grips && deletesGrips, WidgetNeeds.GripDeletion),
                (this is Grips && widget.Parts.Exists(static part => part.Input is PartInput.Hold { Drag: var drag }
                    && (drag.Guide.Constraint.IsSome || drag.Motions.Exists(static motion => Handles.Ranged(motion.By).IsSome))), WidgetNeeds.GripConstraint),
                (widget.Parts.Exists(static part => part.Step.IsSome || part.Scroll.IsSome || !part.Fields.IsEmpty), WidgetNeeds.Wheel),
                (widget.Parts.Exists(static part => part.Input is not PartInput.Passive || part.Click.IsSome || part.Secondary.IsSome), WidgetNeeds.Keys),
                (styles.Exists(static style => style.Depth.IsSome || style.OccludedOpacity.Exists(static opacity => opacity > 0d) || style.GhostedOpacity.Exists(static opacity => opacity > 0d)),
                    WidgetNeeds.DepthOrder),
                (widget.Parts.Exists(static part => part.Primitives.Exists(static primitive => primitive is Primitive.Geometry geometry
                    && (geometry.Display != default || geometry.Material.IsSome))), WidgetNeeds.SurfacePreview),
                (this is Overlay { View: ViewScope.One }, WidgetNeeds.OneViewport),
                (widget.Parts.Exists(static part => part.Primitives.Exists(static primitive => primitive is Primitive.Painting)), WidgetNeeds.Painting),
                (widget.Parts.Exists(static part => part.Primitives.Exists(static primitive => primitive is Primitive.Field or Primitive.Burst or Primitive.Inset)),
                    WidgetNeeds.Metal),
                (widget.Output, WidgetNeeds.Output),
                (widget.Parts.Exists(static part => part.Input is PartInput.Carry), WidgetNeeds.Cursor),
                (styles.Exists(static style => style.Transition.IsSome || style.Leave.IsSome || style.States.Values.Exists(static state => state.Transition.IsSome)), WidgetNeeds.Transition),
                (styles.Exists(static style => style.Tracking.IsSome || style.Uppercase.Exists(static held => held)), WidgetNeeds.KernedText))
            .Filter(static row => row.Item1)
            .Fold(WidgetNeeds.None, static (needs, row) => needs | row.Item2);
    }
}
