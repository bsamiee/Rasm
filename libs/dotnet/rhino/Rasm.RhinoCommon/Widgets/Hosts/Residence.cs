using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum WidgetNeeds {
    None = 0,
    DocumentObject = 1,
    UnselectableObject = 2,
    GripStatus = 4,
    GripDeletion = 8,
    GripConstraint = 16,
    Wheel = 32,
    Keys = 64,
    DepthOrder = 128,
    OneViewport = 256,
    Capture = 512,
    Cursor = 1024,
    Transition = 2048,
    KernedText = 4096,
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
}

public closed record Residence {
    public sealed record Overlay : Residence {
        public Option<RhinoDoc> Document { get; init; }
        public ViewScope View { get; init; } = new ViewScope.Every();
        public Option<Guid> Owner { get; init; }
        public Option<Func<RhinoView, bool>> Viewports { get; init; }
    }

    public sealed record DocumentObject(RhinoDoc Document, ObjectName Name) : Residence {
        public Seq<Guid> Associated { get; init; }
        public bool MovesWithAssociated { get; init; }
        public Option<ObjectAttributes> Attributes { get; init; }
    }

    public sealed record Unselectable(RhinoDoc Document, ObjectName Name) : Residence;

    public sealed record Grips(RhinoDoc Document, Guid Object) : Residence;

    public sealed record Drawn(RhinoDoc Document) : Residence;

    // --- [DOCUMENTS]

    internal Option<RhinoDoc> Held
        => this switch {
            Overlay { Document: var document } => document,
            DocumentObject { Document: var document } or Unselectable { Document: var document } or Grips { Document: var document } or Drawn { Document: var document } => Some(document),
        };

    internal Fin<RhinoDoc> Document => (Held || Optional(RhinoDoc.ActiveDoc)).ToFin(Fault.Of(RhinoReason.Missing, GetType()));

    internal ObjectName Named
        => this switch {
            DocumentObject { Name: var name } or Unselectable { Name: var name } => name,
            Overlay or Grips or Drawn => new ObjectName("", ""),
        };

    // --- [NEEDS]

    internal WidgetNeeds Needs(Widget widget, WidgetPresence presence, bool deletesGrips)
        => Seq(
                (this is DocumentObject, WidgetNeeds.DocumentObject),
                (this is Unselectable, WidgetNeeds.UnselectableObject),
                (this is Grips, WidgetNeeds.GripStatus),
                (this is Grips && deletesGrips, WidgetNeeds.GripDeletion),
                (this is Grips && widget.Parts.Exists(static part => part.Input is PartInput.Hold { Drag: var drag } && (drag.Guide.Constraint.IsSome || !drag.Limits.IsEmpty)), WidgetNeeds.GripConstraint),
                (widget.Parts.Exists(static part => part.Step.IsSome), WidgetNeeds.Wheel),
                (widget.Parts.Exists(static part => part.Input is not PartInput.Passive), WidgetNeeds.Keys),
                (widget.Styles.Exists(static style => style.OccludedOpacity.Exists(static opacity => opacity > 0d) || style.GhostedOpacity.Exists(static opacity => opacity > 0d)), WidgetNeeds.DepthOrder),
                (this is Overlay { View: ViewScope.One }, WidgetNeeds.OneViewport),
                (presence.Captured, WidgetNeeds.Capture),
                (widget.Parts.Exists(static part => part.Input is PartInput.Carry), WidgetNeeds.Cursor),
                (widget.Styles.Exists(static style => style.Transition.IsSome || style.States.Values.Exists(static state => state.Transition.IsSome)), WidgetNeeds.Transition),
                (widget.Styles.Exists(static style => style.Tracking.IsSome || style.Uppercase.Exists(static held => held)), WidgetNeeds.KernedText))
            .Filter(static row => row.Item1)
            .Fold(WidgetNeeds.None, static (needs, row) => needs | row.Item2);
}
