using System.Runtime.CompilerServices;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.RhinoCommon.Widgets.Interaction;

namespace Rasm.Grasshopper.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record ViewportWidget {
    internal abstract Type State { get; }

    internal abstract Seq<Port> Added(WidgetSeat seat);

    internal abstract WidgetInstances Shown(Component owner, WidgetSeat seat, Atom<Option<PoseFrame>> frame);

    internal abstract Option<Func<IDocumentObject, Body>> Body(WidgetSeat seat);

    internal static Seq<Func<IDocumentObject, Body>> Bodies(PortSet ports) => ports.Widgets.Choose(static seat => seat.Widget.Body(seat)).Strict();
}

public sealed record WidgetItem<TState>(TState State, Option<MetaData> Metadata, Option<Site> Source, Site Address) where TState : notnull {
    public Option<Key> Identity { get; init; }
    public Seq<Coverage> Inputs { get; init; }
    public Seq<Coverage> Outputs { get; init; }
    public int Iteration { get; init; }

    internal Coverage Ordinal
        => Outputs.Head.Filter(static at => at.Access is Access.Item).IfNone(() => Coverage.CreateItemCoverage(0, Iteration));

    internal Key Target => Identity.Match(
        Some: static key => key.Under(new Key.Named(nameof(Identity))),
        None: () => new Key.Path([new Key.Named(nameof(Address)),
            .. Address.Path.ToArray().Select(static index => new Key.Ordinal((uint)index)), new Key.Position((uint)Address.Item)]));
}

public sealed record WidgetPresentation<TState>(WidgetItem<TState> Item, TState State, WidgetPresence Presence) where TState : notnull {
    public bool Selected { get; init; }
    public bool DrawWires { get; init; }
    public bool DrawMeshes { get; init; }
    public ObjectDisplayStyle DisplayStyle { get; init; }
}

public sealed record ViewportWidget<TState>(WidgetDefinition<TState> Widget, TimeProvider Clock) : ViewportWidget where TState : notnull {
    public Func<WidgetPresentation<TState>, WidgetPresentation<TState>> Present { get; init; } = static shown => shown;
    public Func<WidgetItem<TState>, WidgetHost.Overlay> Host { get; init; } = static _ => new();

    public Option<Func<WidgetItem<TState>, TState, Seq<(Pear<Mesh> Mesh, bool DrawEdges)>>> Meshes {
        get;
        init => field = value.Map<Func<WidgetItem<TState>, TState, Seq<(Pear<Mesh> Mesh, bool DrawEdges)>>>(static prepare => {
            ConditionalWeakTable<WidgetItem<TState>, Func<TState, Seq<(Pear<Mesh> Mesh, bool DrawEdges)>>> solved = [];
            return (item, state) => solved.GetValue(item, row => memoUnsafe((TState resolved) => prepare(row, resolved).Strict()))(state);
        });
    }

    public Option<Func<WidgetItem<TState>, WidgetState<TState>, Option<ViewportRef>, Widget>> Draw { get; init; }

    public Seq<WidgetLink<TState>> Links { get; init; } = WidgetLink<TState>.Derived;
    public Func<Group<TState>, Seq<Group<TState>>> Canvas { get; init; } = static derived => derived.Rows.IsEmpty ? [] : [derived];
    public Easing Easing { get; init; } = Easing.Linear;

    public Func<WidgetItem<TState>, Site> Address { get; init; } = static item => item.Address;
    public Func<WidgetItem<TState>, Option<Key>> Identify { get; init; } = static _ => None;

    internal override Type State => typeof(TState);

    internal Seq<(WidgetLink<TState> Link, Port Port, bool Owned)> Linked(WidgetSeat seat)
        => (seat switch {
            WidgetSeat.Input { Port: var port } => Links.Map(link => link.Key == WidgetSeat.Whole
                ? (Link: link, Port: port, Owned: true) : (Link: link, Port: link.Port(seat), Owned: false)),
            WidgetSeat.Argument { Inputs: var inputs } => inputs.Choose(input =>
                    (Links.Find(link => link.Key == input.At && link.Fits(input.Port)) || WidgetLink<TState>.At(input.At).Filter(link => link.Fits(input.Port)))
                        .Map(link => (Link: link, input.Port, Owned: true)))
                + Links.Filter(link => !inputs.Exists(input => link.Key.Within(input.At) || input.At.Within(link.Key)))
                    .Map(link => (Link: link, Port: link.Port(seat), Owned: false)),
        }).Strict();

    internal override Seq<Port> Added(WidgetSeat seat) => Linked(seat).Filter(static link => !link.Owned).Map(static link => link.Port).Strict();

    internal override WidgetInstances Shown(Component owner, WidgetSeat seat, Atom<Option<PoseFrame>> frame)
        => new WidgetInstances<TState>(owner, seat, frame, this);

    internal override Option<Func<IDocumentObject, Body>> Body(WidgetSeat seat)
        => Canvas(new Group<TState>(Linked(seat).Filter(static link => !link.Owned).Map(static link => link.Link.Row).Strict()) { Name = Some(seat.Caption) }).Strict() switch {
            { IsEmpty: true } => None,
            var groups => Some(Canvases.Body.Of(Clock, groups, owner =>
                from declared in Conversions.Cast<IDeclaredHost>(owner, owner.InstanceId)
                from instances in declared.Host.Widgets.Find(seat.Id).ToFin(Fault.Of(RhinoReason.Missing, seat.Id))
                from shown in Conversions.Cast<WidgetInstances<TState>>(instances, seat.Id)
                select shown.State)),
        };

    internal double Eased(double progress)
        => (progress, Easing == Easing.Linear) switch {
            (0d or 1d, _) or (_, true) => progress,
            _ => Easing.At(Fraction.Clamped((float)progress)).Map(static eased => eased.Progress).Filter(double.IsFinite).IfNone(progress),
        };
}

internal closed record WidgetSeat(string Id, GrasshopperIO.Name Name, string Caption, ViewportWidget Widget) {
    internal static readonly Key Whole = new Key.Path([]);

    internal sealed record Input(Port Port, ViewportWidget Widget) : WidgetSeat(Port.Key.ToString(), Port.Key, Port.Nomen.Name, Widget);

    internal sealed record Argument(string Id, GrasshopperIO.Name Name, string Caption, ViewportWidget Widget, Seq<(Key At, Port Port)> Inputs)
        : WidgetSeat(Id, Name, Caption, Widget);

    internal Option<Port> Origin
        => this switch {
            Input { Port: var port } => Some(port),
            Argument => None,
        };

    internal Option<GrasshopperIO.Name> Last
        => this switch {
            Input { Port: var port } => Some(port.Key),
            Argument { Inputs: var inputs } => inputs.Last.Map(static input => input.Port.Key),
        };
}
