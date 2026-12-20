using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using GrasshopperIO;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Ports;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Styling;
using Rhino.Display;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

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

public sealed record WidgetPresentation<TState>(TState State, Option<MetaData> Metadata, WidgetPresence Preview) where TState : notnull {
    public bool Selected { get; init; }
    public bool DrawWires { get; init; }
    public bool DrawMeshes { get; init; }
    public ObjectDisplayStyle DisplayStyle { get; init; }
}

public sealed record ViewportWidget<TState>(WidgetDefinition<TState> Widget, TimeProvider Clock) : ViewportWidget where TState : notnull {
    public Func<WidgetPresentation<TState>, WidgetPresence> Present { get; init; } = static context => context.Preview;
    public ViewScope View { get; init; } = new ViewScope.Every();

    /// <summary>Restricts drawing, picking and preview framing to the Rhino views the predicate accepts, beside <see cref="View"/>.</summary>
    public Option<Func<RhinoView, bool>> Viewports { get; init; }

    public Seq<WidgetLink<TState>> Links { get; init; } = WidgetLink.Derived<TState>();
    public Easing Easing { get; init; } = Easing.Linear;

    /// <summary>Maps each matched input site to a unique persistent address. A part identifier can preserve this address when its input path changes.</summary>
    public Func<TState, Site, Site> Address { get; init; } = static (_, site) => site;

    internal override Seq<Port> Ports(Port owner) => Links.Map(link => link.Port(owner)).Strict();

    internal override WidgetInstances Shown(Component owner, Port port, int display, Atom<Option<PoseFrame>> frame)
        => new WidgetInstances<TState>(owner, port, display, frame, this);

    internal override Option<Func<IDocumentObject, BodyFace>> Face(Port port)
        => Conversions.Present<Func<IDocumentObject, BodyFace>>(!Links.IsEmpty, owner => InterfaceBody.Faced(Clock, owner,
            from declared in Conversions.Cast<IDeclaredHost>(owner, owner.InstanceId)
            from instances in declared.Host.Widgets.Find(port.Key.ToString()).ToFin(Fault.Of(RhinoReason.Missing, port.Key))
            from shown in Conversions.Cast<WidgetInstances<TState>>(instances, port.Key)
            select shown.State,
            [new Group<TState>(Links.Map(static link => link.Row).Strict()) { Name = Some(port.Nomen.Name) }]));

    internal double Eased(double progress)
        => (progress, Easing == Easing.Linear) switch {
            (0d or 1d, _) or (_, true) => progress,
            _ => Easing.At(Fraction.Clamped((float)progress)).Map(static eased => eased.Progress).Filter(double.IsFinite).IfNone(progress),
        };
}

public static class WidgetLink {
    public static Seq<WidgetLink<TState>> Derived<TState>() where TState : notnull => Property.Derived<TState>().Choose(static property => property.Open(new Opened<TState>(property))).Strict();

    private sealed record Opened<TState>(Property<TState> Member) : IShapeReader<Option<WidgetLink<TState>>> where TState : notnull {
        public Option<WidgetLink<TState>> Read<T>() where T : notnull => Member is Property<TState, T> { Write.IsSome: true } typed ? Some<WidgetLink<TState>>(new WidgetLink<TState, T>(typed)) : None;
    }
}

public abstract record WidgetLink<TState> where TState : notnull {
    public abstract Key Key { get; }

    internal abstract string Caption { get; }

    internal abstract Port Port(Port owner);

    internal abstract Row<TState> Row { get; }

    internal abstract Fin<(TState State, WidgetBinding Binding)> Read(IDataAccess access, int index, AbstractParameter parameter, Site site, TState state);

    internal abstract bool Same(TState left, TState right);

    internal abstract Fin<ITree> Stored(ITree prior, Seq<(Site Site, TState State)> states);

    internal abstract Seq<(double Value, Option<Scale> Scale)> Split(TState state);

    internal abstract Fin<TState> Posed(TState state, double progress, Func<int, Option<(double From, double To)>> values);
}

public sealed record WidgetLink<TState, T>(Property<TState, T> Property) : WidgetLink<TState> where TState : notnull where T : notnull {
    public override Key Key => Property.Key;

    /// <summary>
    /// Selects the linked site's read and write address. Returning null leaves the value in the founding input.
    /// A shared address gives all matched widgets the same linked input.
    /// </summary>
    public Func<Site, Tree<T>, Site?> Match { get; init; } = static (site, _) => site;
    public Option<Func<T, T, double, Fin<T>>> Interpolate { get; init; }

    internal override string Caption => Property.Name;

    internal override Port Port(Port owner)
        => new Port<T> {
            Key = new Name($"{owner.Key}.{Property.Key.Identifier}"),
            Formerly = [new Name(Property.Key.Identifier)],
            Nomen = new Nomen(Caption, Property.Help.IfNone(Caption)),
            Code = Caption,
            Access = Access.Tree,
            Requirement = Requirement.MayBeMissing,
            Wire = new Wire<T>(),
            Placement = new Placement.Optional(owner.Nomen.Name),
        };

    internal override Row<TState> Row => new Field<TState, T>(Property);

    // --- [SOLUTION]

    internal override Fin<(TState State, WidgetBinding Binding)> Read(IDataAccess access, int index, AbstractParameter parameter, Site site, TState state)
        => from prior in Conversions.Cast<Tree<T>>(parameter.PersistentDataWeak, Key)
           let tree = access.GetTree(index, out Tree<T> solved) ? solved : prior
           let target = Optional(Match(site, tree))
           let pear = target.Bind(at => At(tree, at))
           from value in pear.Map(held => Property.Written(state, held.Item)).IfNone(() => Fin.Succ(state))
           select (value, new WidgetBinding(parameter, target, prior, parameter.IsDriven(), pear.Bind(static held => Optional(held.Meta))));

    internal override bool Same(TState left, TState right) => Property.Read(left) == Property.Read(right);

    internal override Fin<ITree> Stored(ITree prior, Seq<(Site Site, TState State)> states)
        => from tree in Conversions.Cast<Tree<T>>(prior, Key)
           from admitted in states.Traverse(row => Property.Read(row.State)
               .Traverse(value => Property.Domain(row.State).Admitted(value)).As().Map(value => (row.Site, Value: value))).As()
           from edits in toSeq(admitted.GroupBy(static row => row.Site)).Traverse(matches => toSeq(matches.Select(static row => row.Value).Distinct().Take(2)) switch {
               [var value] => Fin.Succ((Site: matches.Key, Pear: value.Map(item => At(tree, matches.Key).Map(pear => pear.WithItem(item)).IfNone(() => Garden.Pear(item))))),
               _ => Fin.Fail<(Site Site, Option<Pear<T>> Pear)>(Fault.Of(RhinoReason.Mismatched, (Key, matches.Key))),
           }).As()
           from written in tree.UpsertSites(edits.Map(static edit => (edit.Site, edit.Pear.ValueUnsafe())))
           select (ITree)written;

    private static Option<Pear<T>> At(Tree<T> tree, Site site)
        => tree.Paths.Index(site.Path) is >= 0 and var twig && site.Item < tree.Twigs[twig].LeafCount
            ? Optional(tree.Pears[twig, site.Item])
            : None;

    // --- [POSES]

    internal override Seq<(double Value, Option<Scale> Scale)> Split(TState state)
        => (from value in Property.Read(state)
            let domain = Property.Domain(state)
            from values in Encoded(value, domain).ToOption().Filter(static parts => parts.ForAll(double.IsFinite))
            let scale = (values.Count, domain, typeof(T)) switch {
                (1, Domain<T>.Measured { Scale: var measured }, _) => Some(measured),
                (1, Domain<T>.Offered { Items.Count: var count }, _) => Some(Scale.Count.Within(0d, count - 1d)),
                (1, _, var flag) when flag == typeof(bool) => Some(Scale.Count.Within(0d, 1d)),
                (1, _, { IsEnum: true }) => Some(Scale.Count.Within(0d, Enum.GetValues(typeof(T)).Length - 1d)),
                _ => Option<Scale>.None,
            }
            select values.Map(component => (component, scale)).Strict()).IfNone([]);

    internal override Fin<TState> Posed(TState state, double progress, Func<int, Option<(double From, double To)>> values)
        => (from value in Property.Read(state)
            let domain = Property.Domain(state)
            from components in Encoded(value, domain).ToOption()
            let ends = components.Map((_, index) => values(index)).Strict()
            where !ends.ForAll(static end => end.IsNone)
            select Sampled(value, domain, components, ends, progress)
                .Bind(sample => EqualityComparer<T>.Default.Equals(value, sample) ? Fin.Succ(state) : Property.Written(state, sample)))
            .IfNone(() => Fin.Succ(state));

    private Fin<T> Sampled(T value, Domain<T> domain, Seq<double> components, Seq<Option<(double From, double To)>> ends, double progress)
        => progress switch {
            0d => Endpoint(value, domain, components, ends, static end => end.From),
            1d => Endpoint(value, domain, components, ends, static end => end.To),
            _ => from first in Endpoint(value, domain, components, ends, static end => end.From)
                 from last in Endpoint(value, domain, components, ends, static end => end.To)
                 from sample in EqualityComparer<T>.Default.Equals(first, last) ? Fin.Succ(first)
                     : Interpolate.Map(blend => blend(first, last, progress)).IfNone(() => Blended(domain, first, last, progress))
                 select sample,
        };

    private static Fin<T> Endpoint(T value, Domain<T> domain, Seq<double> components, Seq<Option<(double From, double To)>> ends, Func<(double From, double To), double> read)
        => Decoded(value, domain, components.Zip(ends, (number, end) => end.Map(read).IfNone(number)).Strict());

    private static Fin<Seq<double>> Encoded(T value, Domain<T> domain)
        => (domain, value) switch {
            (Domain<T>.Offered { Items: var items }, _) => items.Map(static (item, index) => (Item: item, Index: (double)index))
                .Find(row => EqualityComparer<T>.Default.Equals(row.Item, value)).Map(static row => Seq(row.Index))
                .ToFin(Fault.Of(RhinoReason.Missing, value)),
            (_, Transform { IsValid: true, IsAffine: true } affine)
                => Seq(affine.M00, affine.M01, affine.M02, affine.M03, affine.M10, affine.M11, affine.M12, affine.M13, affine.M20, affine.M21, affine.M22, affine.M23),
            (_, Quaternion { IsValid: true, IsZero: false } turn) => Seq(turn.A, turn.B, turn.C, turn.D),
            _ => BoundComponents.Of(value),
        };

    private static Fin<T> Decoded(T held, Domain<T> domain, Seq<double> values)
        => (domain, held) switch {
            (Domain<T>.Offered { Items: var items }, _) => items
                .At(int.Clamp(int.CreateSaturating(double.Round(values[0])), 0, items.Count - 1)).ToFin(Fault.Of(RhinoReason.OutOfRange, values[0])),
            (_, Quaternion) => Conversions.Cast<T>(new Quaternion(values[0], values[1], values[2], values[3])),
            (_, Transform) => Conversions.Cast<T>(Transform.Identity with {
                M00 = values[0],
                M01 = values[1],
                M02 = values[2],
                M03 = values[3],
                M10 = values[4],
                M11 = values[5],
                M12 = values[6],
                M13 = values[7],
                M20 = values[8],
                M21 = values[9],
                M22 = values[10],
                M23 = values[11],
            }),
            _ => BoundComponents.With(held, values),
        };

    private Fin<T> Blended(Domain<T> domain, T start, T end, double progress)
        => (domain, start, end) switch {
            (not Domain<T>.Offered, Plane first, Plane last) => Transformed(Transform.PlaneToPlane(Plane.WorldXY, first), Transform.PlaneToPlane(Plane.WorldXY, last), progress)
                .Bind(static moved => Conversions.Cast<T>(new Plane(moved * Point3d.Origin, moved * Vector3d.XAxis, moved * Vector3d.YAxis))),
            (not Domain<T>.Offered, Transform first, Transform last) => Transformed(first, last, progress).Bind(static moved => Conversions.Cast<T>(moved)),
            (not Domain<T>.Offered, Quaternion first, Quaternion last) => Conversions.Cast<T>(
                Quaternion.Slerp(first, (first.Conjugate * last).Scalar < 0d ? last * -1d : last, double.Clamp(progress, 0d, 1d))),
            (Domain<T>.Measured { Scale: var scale }, _, _) when Domain.Number(start) is { IsSome: true } first
                && Domain.Number(end) is { IsSome: true } last =>
                (from initial in first
                 from to in last
                 from result in Domain.Numbered(Some(start), Measured(scale, initial, to, progress))
                 select result).ToFin(Fault.Of(RhinoReason.Invalid, Property.Key)).Bind(static result => result),
            _ => from first in Encoded(start, domain)
                 from last in Encoded(end, domain)
                 from blended in Decoded(start, domain, first.Zip(last, (initial, final) => double.Lerp(initial, final, progress)).Strict())
                 select blended,
        };

    private static Fin<Transform> Transformed(Transform start, Transform end, double progress)
        => Decomposition.Between(start, end, Rhino.RhinoMath.ZeroTolerance).Bind(sample => sample(double.Clamp(progress, 0d, 1d)));

    internal static double Measured(Scale scale, double start, double end, double progress)
        => scale.Nearest((scale.Curve switch {
            ScaleCurve.Periodic => start + PoseFrame.Delta(scale, start, end) * progress,
            var curve => curve.Unwarped(double.Lerp(curve.Warped(start), curve.Warped(end), progress)) switch {
                > double.NegativeInfinity and < double.PositiveInfinity and var warped => warped,
                _ => double.Lerp(start, end, progress),
            },
        }, scale.Step) switch {
            (var value, > 0d and < double.PositiveInfinity and var step) => scale.Origin + double.Round((value - scale.Origin) / step, MidpointRounding.ToEven) * step,
            (var value, _) => value,
        }).At;
}
