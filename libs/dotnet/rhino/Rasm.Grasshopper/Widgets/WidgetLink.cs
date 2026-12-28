using System.Collections.Generic;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using GrasshopperIO;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Widgets.Drawing;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record WidgetLink<TState> where TState : notnull {
    private sealed record Opened(Property<TState> Member) : IShapeReader<Option<WidgetLink<TState>>> {
        public Option<WidgetLink<TState>> Read<T>() where T : notnull
            => Member switch {
                Property<TState, T> { Write.IsSome: true } typed => Some<WidgetLink<TState>>(new WidgetLink<TState, T>(typed)),
                Property<TState, Option<T>> { Write.IsSome: true } optional => Some<WidgetLink<TState>>(new WidgetLink<TState, T>(optional.Inside())),
                _ => None,
            };
    }

    private sealed record Walked(Seq<Key> Path) : IShapeReader<Property<TState>> {
        public Property<TState> Read<T>() where T : notnull => Property.Of<TState, T>(Path);
    }

    internal static Seq<WidgetLink<TState>> Derived { get; } = Property.Derived<TState>().Choose(Of).Strict() switch {
        { IsEmpty: true } => At(WidgetSeat.Whole).ToSeq(),
        var links => links,
    };

    public abstract Key Key { get; }

    internal abstract Row<TState> Row { get; }

    // --- [PORTS]

    private static Option<WidgetLink<TState>> Of(Property<TState> member)
        => (member.Shape is StateShape.Maybe { Inner: var inner } ? inner.Read(new Opened(member)) : None) || member.Open(new Opened(member));

    internal static Option<WidgetLink<TState>> At(Key key) {
        Seq<Key> path = key is Key.Path { Segments: var segments } ? segments : Seq(key);
        return path.Fold(Some(StateShape.Of<TState>()), static (shape, step) => shape.Bind(held => held.FindMember(step)).Map(static member => member.Shape))
            .Map(shape => shape.Read(new Walked(path))).Bind(Of);
    }

    internal abstract bool Fits(Port port);

    internal abstract Port Port(WidgetSeat seat);

    // --- [DATA]

    internal abstract Fin<(TState State, WidgetBinding Binding)> Read(Solving solving, Port port, WidgetItem<TState> item, TState state);

    internal abstract bool Same(TState left, TState right);

    internal abstract Fin<DocumentEdit> Stored(Component owner, Port port, WidgetBinding binding, Seq<(Site Site, TState State)> states, Guid gesture);

    // --- [POSES]

    internal abstract Seq<(double Value, Option<Scale> Scale)> Split(TState state);

    internal abstract Option<string> Formatted(TState state, int component, double value, QuantityFormat format);

    internal abstract Fin<TState> Posed(TState basis, TState state, double progress, Func<int, (Option<double> From, Option<double> To)> values);
}

public sealed record PoseComponents<T>(Func<T, Seq<double>> Read, Func<T, Seq<double>, Fin<T>> Write) where T : notnull {
    public Seq<Option<Scale>> Scales { get; init; }
}

public sealed record WidgetLink<TState, T>(Property<TState, T> Property) : WidgetLink<TState> where TState : notnull where T : notnull {
    private static readonly StateShape s_shape = StateShape.Of<T>();
    private static readonly Scale s_unit = Scale.Percent with { Step = 0d };
    private static readonly Seq<T> s_booleans = toSeq(new[] { false, true }.OfType<T>()).Strict();
    private static readonly bool s_compact = s_shape is StateShape.Sequence { Element: not StateShape.Maybe } && Slot.Element(typeof(T)).IsNone;

    public override Key Key => Property.Key;

    public Func<WidgetItem<TState>, Tree<T>, Option<Site>> Locate { get; init; } = static (item, _) => Some(item.Address);
    public Option<PoseComponents<T>> Components { get; init; }
    public Option<Func<T, T, double, Fin<T>>> Interpolate { get; init; }

    internal override Row<TState> Row => new Field<TState, T>(Property);

    // --- [PORTS]

    internal override bool Fits(Port port) => Inlet.Plain(typeof(T), new Slot()).Ports is [var only] && only.ValueType == port.ValueType;

    internal override Port Port(WidgetSeat seat) {
        string label = string.Join('.', (Property.Key is Key.Path { Segments: var segments } ? segments : Seq(Property.Key)).Map(static segment => segment.Identifier));
        return new Port<T> {
            Key = new Name($"{seat.Name}.{label}"),
            Formerly = [new Name(label)],
            Nomen = new Nomen(Property.Name, Property.Help.IfNone(Property.Name)),
            Code = Property.Name,
            Access = Access.Tree,
            Requirement = Requirement.MayBeMissing,
            Wire = new Wire<T>(),
            Placement = new Placement.Optional(seat.Caption),
        };
    }

    // --- [DATA]

    internal override Fin<(TState State, WidgetBinding Binding)> Read(Solving solving, Port port, WidgetItem<TState> item, TState state)
        => from index in solving.Layout.Located(port, Side.Input)
           from parameter in Conversions.Cast<AbstractParameter>(solving.Layout.Inputs[index], Key)
           from prior in Conversions.Cast<Tree<T>>(parameter.PersistentDataWeak, Key)
           let tree = solving.Access.GetTree(index, out Tree<T> solved) ? solved : prior
           let target = Locate(item, tree)
           let pear = target.Bind(at => PearAt(tree, at))
           from value in pear.Map(held => Property.Written(state, held.Item)).IfNone(() => state)
           select (value, new WidgetBinding(parameter, Access.Item, target, prior,
               parameter.IsDriven() || target.Bind(at => PearAt(prior, at)).Exists(static held => held.Meta.HasReferenceId()),
               pear.Map(static held => held.Meta ?? MetaData.Empty)));

    private static Option<Pear<T>> PearAt(Tree<T> tree, Site site)
        => tree.IsCoincidentWith(site) ? Optional(tree.Pears[site]) : None;

    internal override bool Same(TState left, TState right) => Property.Read(left) == Property.Read(right);

    internal override Fin<DocumentEdit> Stored(Component owner, Port port, WidgetBinding binding, Seq<(Site Site, TState State)> states, Guid gesture)
        => from admitted in states.Traverse(row => Property.Read(row.State)
               .Traverse(value => Property.Domain(row.State).Admitted(value)).As().Map(value => (row.Site, Value: value))).As()
           from edits in toSeq(admitted.GroupBy(static row => row.Site)).Traverse(sites => toSeq(sites.Select(static row => row.Value).Distinct().Take(2)) switch {
               [var value] => value.Match(Some: held => Carried(port, held), None: static () => Fin.Succ<object?>(value: null)).Map(held => (Site: sites.Key, Held: held)),
               _ => Fault.Of(RhinoReason.Mismatched, (Key, sites.Key)),
           }).As()
           from stored in binding.Parameter.Match(
               Some: parameter => edits.FoldM(binding.Persistent, (tree, edit) => port.Wire.Packed(binding.Access, edit.Held)
                       .Map(data => tree.WithData(edit.Site, binding.Access, data, preserve: edit.Held is not (IPear or ITwig or ITree), s_compact))).As()
                   .Map(tree => DocumentEdit.SetData(parameter, tree, Some(binding.Persistent), gesture)),
               None: () => edits.Head.ToFin(Fault.Of(RhinoReason.Missing, Key)).Bind(edit => port.Stored(owner, edit.Held)))
           select stored;

    private static Fin<object?> Carried(Port port, T value)
        => port.ValueType == typeof(T) || Outlet.Projection(s_shape) is not { } project ? Fin.Succ<object?>(value) : project(value);

    // --- [POSES]

    private Option<(T Value, Domain<T> Domain, Seq<double> Parts)> PoseOf(TState state)
        => from value in Property.Read(state)
           let domain = Property.Domain(state)
           from components in Encoded(value, domain).ToOption()
           select (value, domain, components);

    internal override Seq<(double Value, Option<Scale> Scale)> Split(TState state)
        => PoseOf(state).Map(pose => pose.Parts.Map((part, index) => (part, Channel(pose.Value, pose.Domain, pose.Parts.Count, index))).Strict()).IfNone([]);

    internal override Option<string> Formatted(TState state, int component, double value, QuantityFormat format)
        => double.IsFinite(value)
            ? from pose in PoseOf(state)
              where component >= 0 && component < pose.Parts.Count
              from text in (Components.IsNone && pose.Parts.Count is 1
                  ? Picked(Choices(pose.Value, pose.Domain), value).Map(item => pose.Domain.Written(format, item)) : None)
                  || Channel(pose.Value, pose.Domain, pose.Parts.Count, component).Map(scale => format.Write(scale.Notation, value))
              select text
            : None;

    private static Seq<T> Choices(T value, Domain<T> domain)
        => domain switch {
            Domain<T>.Offered offered => offered.Items,
            Domain<T>.Measured => [],
            Domain<T>.Any or Domain<T>.File or Domain<T>.Text => value switch {
                bool => s_booleans,
                Enum choice => toSeq(Enum.GetValues(choice.GetType()).OfType<T>()).Strict(),
                _ => s_shape switch {
                    StateShape.Choice { Items: var items } => toSeq(items.Map(static item => item.Item).OfType<T>()).Strict(),
                    StateShape.Cases { Instances: var instances } => toSeq(instances.OfType<T>()).Strict(),
                    StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
                },
            },
        };

    private static Option<T> Picked(Seq<T> choices, double at)
        => !choices.IsEmpty && double.IsFinite(at)
            ? choices.At(int.Clamp(int.CreateSaturating(double.Round(at, MidpointRounding.ToEven)), 0, choices.Count - 1))
            : None;

    private Option<Scale> Channel(T value, Domain<T> domain, int count, int index)
        => Components.Map(codec => codec.Scales.At(index).Flatten()).IfNone(() =>
            (count, value) switch {
                (1, _) when domain is Domain<T>.Measured measured => Some(measured.Scale),
                (1, _) when Choices(value, domain) is { Count: > 0 and var length } => Some(Scale.Count.Within(0d, length - 1d)),
                (1, Angle angle) => Some(new Scale(new Notation.Angle(angle.Unit))),
                (1, IQuantity quantity) => Some(new Scale(new Notation.Physical(quantity.UnitKey))),
                (1, _) when s_shape is StateShape.Value { Notation: var notation } && notation.IsSome => notation.Map(static held => new Scale(held)),
                (1, _) when !typeof(T).IsEnum && Type.GetTypeCode(typeof(T)) is >= TypeCode.SByte and <= TypeCode.UInt64 => Some(Scale.Count),
                (4, Unicolour) => Some(index is 0 ? (Scale.Angle with { Step = 0d, Curve = new ScaleCurve.Periodic(double.Tau) }).Within(0d, double.Tau) : s_unit),
                (_, UnitPoint or UnitLine or UnitRect) => Some(s_unit),
                _ => None,
            });

    internal override Fin<TState> Posed(TState basis, TState state, double progress, Func<int, (Option<double> From, Option<double> To)> values)
        => (from pose in PoseOf(basis)
            let ends = pose.Parts.Map((_, index) => values(index)).Strict()
            where ends.Exists(static end => end.From.IsSome || end.To.IsSome)
            select Sampled(pose.Value, pose.Domain, pose.Parts.Zip(ends, static (at, end) => (end.From.IfNone(at), end.To.IfNone(at))).Strict(), progress)
                .Bind(sample => Property.Read(state) == Some(sample) ? state : Property.Written(state, sample)))
            .IfNone(() => state);

    private Fin<T> Sampled(T value, Domain<T> domain, Seq<(double From, double To)> ends, double progress)
        => progress switch {
            0d => Decoded(value, domain, ends.Map(static end => end.From).Strict()),
            1d => Decoded(value, domain, ends.Map(static end => end.To).Strict()),
            _ => from first in Decoded(value, domain, ends.Map(static end => end.From).Strict())
                 from last in Decoded(value, domain, ends.Map(static end => end.To).Strict())
                 from sample in EqualityComparer<T>.Default.Equals(first, last) ? first
                     : Interpolate.Map(blend => blend(first, last, progress)).IfNone(() => Blended(domain, first, last, progress))
                 select sample,
        };

    private Fin<Seq<double>> Encoded(T value, Domain<T> domain)
        => Components.Map(codec => Fin.Succ(codec.Read(value).Strict()))
            .IfNone(() => (domain, value, Choices(value, domain)) switch {
                (_, _, var items) when domain is Domain<T>.Offered || !items.IsEmpty => items.Map(static (item, index) => (Item: item, Index: (double)index))
                    .Find(row => EqualityComparer<T>.Default.Equals(row.Item, value)).Map(static row => Seq(row.Index))
                    .ToFin(Fault.Of(RhinoReason.Missing, value)),
                (_, Transform { IsValid: true, IsAffine: true } affine, _)
                    => toSeq(affine.ToDoubleArray(rowDominant: true).Take(12)).Strict(),
                (_, Quaternion { IsValid: true, IsZero: false } turn, _) => Seq(turn.A, turn.B, turn.C, turn.D),
                _ => BoundComponents.Of(value),
            }).Bind(parts => Fault.Unless(!parts.IsEmpty && parts.ForAll(double.IsFinite), RhinoReason.Unavailable, Key).Map(_ => parts));

    private Fin<T> Decoded(T held, Domain<T> domain, Seq<double> values)
        => Components.Map(codec => codec.Write(held, values)).IfNone(() => (domain, held, Choices(held, domain)) switch {
            (_, _, var items) when domain is Domain<T>.Offered || !items.IsEmpty
                => values is [var at] ? Picked(items, at).ToFin(Fault.Of(RhinoReason.OutOfRange, at)) : Fault.Of(RhinoReason.Mismatched, (Key, values.Count)),
            (_, Quaternion, _) => values is [var a, var b, var c, var d] && values.ForAll(double.IsFinite)
                && new Quaternion(a, b, c, d) is { IsValid: true, IsZero: false } turn
                ? Conversions.Cast<T>(turn) : Fault.Of(RhinoReason.Invalid, Key),
            (_, Transform, _) => values is [var m00, var m01, var m02, var m03, var m10, var m11, var m12, var m13, var m20, var m21, var m22, var m23]
                && values.ForAll(double.IsFinite)
                && (Transform.Identity with {
                    M00 = m00,
                    M01 = m01,
                    M02 = m02,
                    M03 = m03,
                    M10 = m10,
                    M11 = m11,
                    M12 = m12,
                    M13 = m13,
                    M20 = m20,
                    M21 = m21,
                    M22 = m22,
                    M23 = m23,
                }) is { IsValid: true, IsAffine: true } affine
                ? Conversions.Cast<T>(affine) : Fault.Of(RhinoReason.Invalid, Key),
            _ => BoundComponents.With(held, values),
        });

    private Fin<T> Blended(Domain<T> domain, T start, T end, double progress)
        => (Components.IsNone && domain is not Domain<T>.Offered, start, end) switch {
            (true, Plane first, Plane last) => Transformed(Transform.PlaneToPlane(Plane.WorldXY, first), Transform.PlaneToPlane(Plane.WorldXY, last), progress)
                .Bind(static moved => Conversions.Cast<T>(new Plane(moved * Point3d.Origin, moved * Vector3d.XAxis, moved * Vector3d.YAxis))),
            (true, Transform first, Transform last) => Transformed(first, last, progress).Bind(static moved => Conversions.Cast<T>(moved)),
            (true, Quaternion first, Quaternion last) => Conversions.Cast<T>(
                Quaternion.Slerp(first, (first.Conjugate * last).Scalar < 0d ? last * -1d : last, double.Clamp(progress, 0d, 1d))),
            _ => from first in Encoded(start, domain)
                 from last in Encoded(end, domain)
                 from sized in Fault.Unless(first.Count == last.Count, RhinoReason.Mismatched, Key)
                 from blended in Decoded(start, domain, first.Zip(last).Map((pair, index) => Channel(start, domain, first.Count, index)
                     .Map(scale => PoseFrame.Measured(scale, pair.First, pair.Second, progress)).IfNone(() => double.Lerp(pair.First, pair.Second, progress))).Strict())
                 select blended,
        };

    private static Fin<Transform> Transformed(Transform start, Transform end, double progress)
        => Decomposition.Between(start, end, Rhino.RhinoMath.ZeroTolerance).Bind(sample => sample(double.Clamp(progress, 0d, 1d)));
}
