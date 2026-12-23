using System.Runtime.CompilerServices;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Ports;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Styling;

namespace Rasm.Grasshopper.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record ViewportWidget {
    internal abstract Seq<Port> Ports(Port owner);

    internal abstract WidgetInstances Shown(Component owner, Port port, int display, Atom<Option<PoseFrame>> frame);

    internal abstract Option<Func<IDocumentObject, BodyFace>> Face(Port port);

    internal static Option<Body> Body(Seq<Port> inputs)
        => inputs.Choose(static port => port.Placement is Placement.Viewport { Widget: var widget } ? widget.Face(port) : None).Strict() switch {
            { IsEmpty: true } => None,
            var faces => Some(new Body(faces)),
        };
}

public sealed record WidgetItem<TState>(TState State, Option<MetaData> Metadata, Option<Site> Source, Site Address) where TState : notnull {
    public Option<Key> Identity { get; init; }
    public Coverage Input { get; init; }
    public Seq<Coverage> Outputs { get; init; }
    public int Iteration { get; init; }

    internal Key Target => Identity.Match(
        Some: static key => key.Under(new Key.Named(nameof(Identity))),
        None: () => new Key.Path([new Key.Named(nameof(Address)),
            .. Address.Path.ToArray().Select(static index => new Key.Ordinal((uint)index)), new Key.Position((uint)Address.Item)]));
}

public sealed record WidgetPresentation<TState>(WidgetItem<TState> Item, TState State, WidgetPresence Preview) where TState : notnull {
    public bool Selected { get; init; }
    public bool DrawWires { get; init; }
    public bool DrawMeshes { get; init; }
    public ObjectDisplayStyle DisplayStyle { get; init; }
}

public sealed record ViewportWidget<TState>(WidgetDefinition<TState> Widget, TimeProvider Clock) : ViewportWidget where TState : notnull {
    public Func<WidgetPresentation<TState>, WidgetPresence> Present { get; init; } = static context => context.Preview;
    public Func<WidgetPresentation<TState>, (bool Wires, bool Faces)> Layers { get; init; } = static context => (context.DrawWires, context.DrawMeshes);
    public ViewScope View { get; init; } = new ViewScope.Every();

    public Option<Func<WidgetItem<TState>, ViewportRef, bool>> Viewport { get; init; }

    public Option<Func<WidgetItem<TState>, TState, Seq<(Pear<Mesh> Mesh, bool DrawEdges)>>> Meshes {
        get;
        init => field = value.Map<Func<WidgetItem<TState>, TState, Seq<(Pear<Mesh> Mesh, bool DrawEdges)>>>(static prepare => {
            ConditionalWeakTable<WidgetItem<TState>, Func<TState, Seq<(Pear<Mesh> Mesh, bool DrawEdges)>>> solved = [];
            return (item, state) => solved.GetValue(item, row => memoUnsafe((TState resolved) => prepare(row, resolved).Strict()))(state);
        });
    }

    public Option<Func<WidgetItem<TState>, WidgetState<TState>, Option<ViewportRef>, Widget>> Draw { get; init; }
    public bool UseManaged { get; init; }

    public Seq<WidgetLink<TState>> Links { get; init; } = WidgetLink.Derived<TState>();
    public Func<Group<TState>, Seq<Group<TState>>> Canvas { get; init; } = static derived => derived.Rows.IsEmpty ? [] : [derived];
    public Easing Easing { get; init; } = Easing.Linear;

    public Func<WidgetItem<TState>, Site> Address { get; init; } = static item => item.Address;
    public Func<WidgetItem<TState>, Option<Key>> Identify { get; init; } = static _ => None;

    internal override Seq<Port> Ports(Port owner) => Links.Map(link => link.Port(owner)).Strict();

    internal override WidgetInstances Shown(Component owner, Port port, int display, Atom<Option<PoseFrame>> frame)
        => new WidgetInstances<TState>(owner, port, display, frame, this);

    internal override Option<Func<IDocumentObject, BodyFace>> Face(Port port)
        => Canvas(new Group<TState>(Links.Map(static link => link.Row).Strict()) { Name = Some(port.Nomen.Name) }).Strict() switch {
            { IsEmpty: true } => None,
            var groups => Some<Func<IDocumentObject, BodyFace>>(owner => InterfaceBody.Faced(Clock, owner,
                from declared in Conversions.Cast<IDeclaredHost>(owner, owner.InstanceId)
                from instances in declared.Host.Widgets.Find(port.Key.ToString()).ToFin(Fault.Of(RhinoReason.Missing, port.Key))
                from shown in Conversions.Cast<WidgetInstances<TState>>(instances, port.Key)
                select shown.State,
                groups)),
        };

    internal double Eased(double progress)
        => (progress, Easing == Easing.Linear) switch {
            (0d or 1d, _) or (_, true) => progress,
            _ => Easing.At(Fraction.Clamped((float)progress)).Map(static eased => eased.Progress).Filter(double.IsFinite).IfNone(progress),
        };
}
