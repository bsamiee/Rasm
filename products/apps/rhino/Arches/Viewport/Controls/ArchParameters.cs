using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Linq.Expressions;
using Arches.Placement;
using Arches.Viewport.Inspection;
using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rhino;

namespace Arches.Viewport.Controls;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class RingBack {
    public static readonly RingBack Nothing = new(0d, static (_, _) => []);
    [Display(Name = "Lip of mortar")]
    public static readonly RingBack Lip = new(0d, static (width, _) => [new() { Strip = true, Thickness = width, Kind = UnitKind.Mortar }]);
    public static readonly RingBack Cover = new(0d, static (width, proud) => [Flat(UnitKind.Cover, width, proud)]);
    public static readonly RingBack Hood = new(0.5, static (width, proud) => [new() { Proud = proud, Kind = UnitKind.Dentil }, Flat(UnitKind.Hood, width, proud) with { Returns = 4d }]);

    [Description("How far it stands out of the wall where nobody said, in headers")]
    public double Proud { get; }

    [UseDelegateFromConstructor]
    public partial Seq<ArchOrder> Orders(double width, double proud);

    private static ArchOrder Flat(UnitKind kind, double width, double proud) => new() { Strip = true, Length = 2d, Thickness = width, Kind = kind with { Projection = proud } };

    public static RingBack Of(Seq<ArchOrder> orders)
        => orders.Last.Bind(static last => toSeq(Items).Find(back => back.Orders(1d, 0d).Last.Exists(outermost => outermost.Kind == last.Kind with { Projection = 0d }))).IfNone(Nothing);
}

[SmartEnum]
internal sealed partial class ScreenLay {
    public static readonly ScreenLay None = new(static _ => Option<ArchScreen>.None);
    public static readonly ScreenLay Chequer = new(static ring => Of(ring, closed: false));
    public static readonly ScreenLay Closed = new(static ring => Of(ring, closed: true));

    [UseDelegateFromConstructor]
    public partial Option<ArchScreen> Laid(ArchRing ring);

    private static Option<ArchScreen> Of(ArchRing ring, bool closed) {
        (double header, double held) = (RingOrders.Of(ring).Header, ring.Depth / 2d);
        double depth = double.Min(header, held);
        return ring.Screen.IfNone(() => new ArchScreen(header, header / 2d, depth) { Back = ring.Depth - depth }) with { Closed = closed };
    }
}

internal sealed record RingOrders(int Rings, [property: Description("How far each ring stands back behind the one outside it")] double RingStep, ArchOrder Bearing, Option<ArchOrder> Strip) {
    private static readonly ArchOrder s_strip = new() { Strip = true, Thickness = 0.5, Kind = UnitKind.Strip };

    [Description("Thickness of a header, which the widths of the orders are counted in")]
    internal double Header { get; init; }

    [Description("Headers each ring is deep. From two on long bricks tie it through and no joint runs round it")]
    public int HeadersDeep { get => Bearing.Headers; init => Bearing = Bearing with { Headers = value }; }

    [Description("Leave the wedge to the joints and cut no brick")]
    public bool WholeBricks { get => Bearing.Rough; init => Bearing = Bearing with { Rough = value }; }

    [Description("A plain strip a quarter brick wide along the edge of the opening, as Persian arches have it")]
    public bool EdgeStrip { get => Strip.IsSome; init => Strip = value ? Strip || Some(s_strip) : None; }

    [Description("What lies between the rings and the wall: mortar, flat bricks end to end, or a hood on bricks that stand out")]
    public RingBack Back { get; init => (field, BackWidth, BackProud) = (value, Header / 2d, value.Proud * Header); } = RingBack.Nothing;

    public double BackWidth { get; init; }

    [Description("How far the cover or the hood stands out of the wall")]
    public double BackProud { get; init; }

    [Description("How far every second brick along the opening stops short of its edge")]
    public double ToothedEdge { get; init; }

    [Description("Rows of brick ends and holes between one ring and the next, as nested arches have them")]
    public int Chequer { get; init; }

    internal Seq<ArchOrder> Laid
        => (Strip.ToSeq() + ArchOrder.Recessed(Rings, RingStep, Bearing).Map((ring, place) => Seq(place is 0 ? ring with { Toothed = ToothedEdge } : ring)
                + (Chequer > 0 && place < Rings - 1 ? Seq(new ArchOrder { Headers = Chequer, Open = true, Kind = UnitKind.Chequer with { Projection = ring.Kind.Projection } }) : [])).Flatten()
            + Back.Orders(BackWidth / Header, BackProud)).Strict();

    private static (int Headers, double Share) Summed(Seq<ArchOrder> laid) => (laid.Sum(static order => order.Headers), laid.Sum(static order => order.Headers * order.Thickness));

    private static double HeaderOf(ArchRing ring) => Summed(ring.Orders) switch { var (headers, share) => (ring.Crown - (headers - 1) * ring.Joint) / share };

    [Description("Thickness a ring comes to with these orders, its bricks as thick as they are now")]
    internal static double Thickness(ArchRing ring, Seq<ArchOrder> orders)
        => Summed(orders) switch { var (headers, share) => HeaderOf(ring) * share + (headers - 1) * ring.Joint };

    [Description("How far out of the soffit a count of orders reaches: where none would stand, and how much each one adds")]
    internal static (double Offset, double Pace) Reach(ArchRing ring, Func<int, RingOrders> counted) {
        double first = Thickness(ring, counted(1).Laid);
        double pace = Thickness(ring, counted(2).Laid) - first;
        return (first - pace, pace);
    }

    internal static RingOrders Of(ArchRing ring) {
        Seq<ArchOrder> bearing = ring.Orders.Filter(static order => order.Bears && !order.Kind.Is(UnitKind.Dentil)).Strict();
        (RingBack back, double header) = (RingBack.Of(ring.Orders), HeaderOf(ring));
        ArchOrder outermost = ring.Orders[^1];
        return new(bearing.Count, bearing is [var inner, var outer, ..] ? outer.Kind.Projection - inner.Kind.Projection : 0d, bearing[^1] with { Toothed = 0d },
            ring.Orders.Head.Filter(static first => first.Strip)) {
            ToothedEdge = bearing[0].Toothed, Chequer = ring.Orders.Find(static order => order.Open).Map(static order => order.Headers).IfNone(0), Header = header, Back = back, BackWidth = back == RingBack.Nothing ? 0d : outermost.Thickness * header, BackProud = back == RingBack.Nothing ? 0d : outermost.Kind.Projection,
        };
    }
}

// --- [VALUES] --------------------------------------------------------------------------

internal static class ArchParameters {

    // --- [BINDINGS]

    public static Handle Incremented(WidgetState<ArchState> state, Handle handle) {
        return handle.Grip.Input switch {
            PartInput.Hold { Drag.Motions: [.., { By: Bound<double> { Domain: Domain<double>.Measured { Scale: var scale } } }] } hold => Ruled(hold, scale),
            PartInput.Passive or PartInput.Press or PartInput.Choose or PartInput.Hold or PartInput.Enclose or PartInput.Carry => handle,
        };

        Handle Ruled(PartInput.Hold hold, Scale scale) {
            ArchSnap choice = state.Value.Snap;
            bool length = scale.Notation is Notation.Spatial;
            Seq<Graduation> divisions = scale.Notation switch {
                Notation.Spatial => choice.Lengths(state.Units, state.Value.Span),
                Notation.Angle => Graduation.Angular(state.Document),
                Notation.Number or Notation.Time or Notation.Physical => handle.Graduations.IsEmpty && scale.Step is > 0d and var step
                    ? [new Graduation(step, scale.Notation)] : handle.Graduations,
            };
            return handle with {
                Graduations = divisions,
                Grip = handle.Grip with { Input = hold with { Drag = hold.Drag with { GridSnap = length, Ruling = Some((divisions, choice.Enabled)) } } },
            };
        }
    }

    private static Property<ArchState, double> Length(Property<ArchState, double> value, Func<ArchState, Scale> scale)
        => Ruled(value, state => scale(state) with { Whole = Some(state.Span) }).Rescaled(static state => state.Metres);

    private static Property<ArchState, T> Ruled<T>(Property<ArchState, T> value, Func<ArchState, Scale> scale) where T : notnull
        => value with { Domain = state => new Domain<T>.Measured(scale(state)) };

    private static Property<ArchState, T> Stone<T>(Expression<Func<ArchRing, T>> member) where T : notnull {
        Property<ArchState, T> property = Property.Of(static (ArchState state) => state.Arch.Ring, member);
        return property with {
            Write = property.Write.Map<Func<ArchState, T, Fin<ArchState>>>(static write => (state, value) => write(state, value).Bind(next => state.Fitted(next.Arch))),
        };
    }

    private static Property<ArchState, T> Stone<T>(Expression<Func<ArchRing, T>> member, Func<ArchRing, T, ArchRing> change) where T : notnull
        => Stone(member) with {
            Write = Some<Func<ArchState, T, Fin<ArchState>>>((state, value) => state.Fitted(state.Arch with { Ring = state.Arch.Ring.Map(ring => change(ring, value)) })),
        };

    private static Property<ArchState, T> Own<T>(Property<ArchState, T> value) where T : notnull
        => value.Under<ArchState>(static state => state.Touched ? Some(state) : None, static (_, next) => next) with {
            Write = value.Write.Map<Func<ArchState, T, Fin<ArchState>>>(static write => (state, next) => state.Touched ? write(state, next) : state),
        };

    private static Property<ArchState, T> Beside<T>(Property<ArchState, T> value, double still) where T : notnull
        => value with { Key = still is 0d ? value.Key : new Key.Ordinal((uint)(2d * still)).Under(value.Key) };

    private static Seq<Detent> Shared(ArchState state, string part, Func<Arch, double> at)
        => state.Beside.Map(other => new Detent(at(other.Bay), LocalText.Of(part, ArchState.Titled(other.Bay.Shape)).Local) { Of = other.Id })
            .Filter(static mark => mark.At > 0d).Strict();

    // --- [SHAPE]

    extension(RiseRange range) {
        internal Scale ToScale() {
            return Scale.Length.Within(At(range.Low, range.Below), At(range.High, range.Above)) with {
                Signed = true,
                Detents = toSeq(range.Proportions.DistinctBy(static name => name.Rise)).Map(static name => new Detent(name.Rise, ArchState.Called(name))).Strict(),
            };

            static Limit At(double rise, Option<MasonryReason> refusal) => refusal.Map(reason => Limit.Of(rise, reason)).IfNone(rise);
        }
    }

    private const double Narrowest = 0.3;

    private static readonly double s_maximumDistance = double.Sqrt(double.MaxValue);

    private static Scale Rises(ArchState state) {
        Scale rises = state.Reach.Map(reach => reach.Rescaled(state.Span))
            .IfNone(() => state.Arch.Row.Rail.IsSome ? OnCurve(double.Abs(state.Rise)) with { Signed = true }
                : Scale.Length.Above(Limit.Of(Narrowest * state.Metre * double.Abs(state.Arch.Shape.Rise), ArchReason.SpanFollows)) with { Signed = true });
        return rises with {
            High = double.IsPositiveInfinity(rises.High) && state.Arch.Shape.Profile.Foiled ? s_maximumDistance : rises.High,
            Detents = rises.Detents + (state.Arch.Plumb && !state.Type.HasSkewback && !state.Arch.Shape.Profile.Foiled
                ? Shared(state, "Crown of {0}", other => other.Plumb ? (other.Top - state.Arch.Facing.Origin) * state.Arch.Up : 0d)
                : []),
        };
    }

    private static Scale OnCurve(double length) {
        Limit span = Limit.Of(length, ArchReason.CurveSetsSpan);
        return Scale.Length.Within(span, span);
    }

    public static Property<ArchState, double> Rise { get; } = Length(
        Property.Of(static (ArchState state) => state.Rise, static (state, rise) => state.Risen(rise)),
        Rises);

    public static Option<Property<ArchState, double>> Radius(ArchState state, Scale rises, int index)
        => state.Type.Own.Bind(own => RadiusOn(state, rises, own.ToScale().Rescaled(state.Span), index));

    private static Option<Property<ArchState, double>> RadiusOn(ArchState state, Scale rises, Scale own, int index) {
        ArchShape shape = state.Arch.Shape;
        double span = state.Span;
        double At(double height) {
            ArchProfile profile = shape.Taking(shape.Type, height / span).Profile;
            return profile.Arcs.At(index).Map(static arc => arc.Radius).IfNone(() => profile.Arcs[^1].Radius) * span;
        }

        Limit start = own.Low.At > rises.Low.At ? own.Low : rises.Low;
        Limit end = own.High.At < rises.High.At ? own.High : rises.High;
        double anchor = double.Abs(state.Rise);
        double radiusAtAnchor = shape.Profile.Arcs[index].Radius * span;
        Limit low = start with { At = At(start.At) };
        Limit high = double.IsFinite(end) ? end with { At = At(end.At) } : end;
        bool offered = !low.At.AlmostEqualRelative(high.At, ArchProfile.Tolerance) && low.At != high.At && start.At <= anchor && anchor <= end.At
            && radiusAtAnchor >= double.Min(low.At, high.At) && radiusAtAnchor <= double.Max(low.At, high.At);

        Scale radii = Scale.Length.Within(low.At < high.At ? low : high, low.At < high.At ? high : low) with {
            Detents = rises.Detents.Filter(mark => mark.At >= start && mark.At <= end)
                .Map(mark => mark with { At = At(mark.At) }).Filter(static mark => double.IsFinite(mark.At)).Strict(),
        };
        Fin<ArchState> Risen(ArchState held, double radius) {
            double limit = double.IsFinite(end) ? end.At : double.Max(anchor, 2d * radius + span);
            double Edge(double distance) => double.Min(At(distance), double.MaxValue) - radius;
            (double from, double to) = (radius < radiusAtAnchor) == (low.At < high.At) ? (start.At, anchor) : (anchor, limit);
            return radius.AlmostEqualRelative(radiusAtAnchor, ArchProfile.Tolerance) ? held
                : Brent.TryFindRoot(Edge, from, to, ArchProfile.Tolerance * span, 100, out double height)
                    ? held.Shaped(held.Arch.Shape.Taking(shape.Type, double.CopySign(height / span, held.Rise)))
                    : Fault.Of(ArchReason.RadiusMissed, radius);
        }

        return offered ? Some(Own(Length(new Property<ArchState, double>(new Key.Ordinal((uint)index).Under(Rise.Key), "Radius",
            held => held.Arch.Shape.Profile.Arcs.At(index).Map(arc => arc.Radius * held.Span)) { Write = Some(Risen) }, _ => radii))) : None;
    }

    internal static Domain<ArchType>.Offered Types { get; } = new(toSeq(ArchType.Items));

    public static Property<ArchState, ArchType> Type { get; } =
        Property.Of(static (ArchState state) => state.Type, static (state, type) =>
            state.Shaped(state.Arch.Shape.Taking(type)).Map(next => next with {
                Menu = state.Menu.Map(menu => menu with { Family = type.Family }),
            })) with {
            Domain = static state => new Domain<ArchType>.Offered(state.Family.Types),
        };

    public static Property<ArchState, string> Name { get; } = new(new Key.Named(nameof(Name)), nameof(Name), static state => state.Title) {
        Help = "Any name an arch goes by, in Persian or Latin letters. It sets the shape and the rise",
        Domain = static _ => new Domain<string>.Text(new TextRules { Placeholder = "panj-o-haft tond" }),
        Write = Some<Func<ArchState, string, Fin<ArchState>>>(static (state, text) => string.Equals(text, state.Title, StringComparison.Ordinal) ? state
            : ArchShape.Of(text).Bind(named => state.Shaped(state.Arch.Shape.Taking(named.Type, double.CopySign(named.Rise, state.Rise))))),
    };

    public static Property<ArchState, ArchFamily> Family { get; } =
        Property.Of(static (ArchState state) => state.Family, static (state, family) => state with {
            Menu = new ProfileMenu(family, state.Menu.Bind(static menu => menu.Viewport)),
        });

    public static Property<ArchState, ArchCrown> Crown { get; } =
        Property.Of(static (ArchState state) => state.Crown, static (state, crown) => state.Shaped(state.Arch.Shape.Crowned(crown))) with {
            Domain = static state => new Domain<ArchCrown>.Offered(state.Type.Crowns),
        };

    public static Property<ArchState, int> Lobes { get; } = Ruled(
        Property.Of(static (ArchState state) => state.Lobes, static (state, lobes) => state.Shaped(state.Arch.Shape.Lobed(lobes))),
        static _ => Scale.Count.Within(Limit.Of(2d, MasonryReason.LobesFew), Limit.Of(ArchShape.MaximumLobes, MasonryReason.LobesMany)));

    // --- [PLACE]

    private static Property<ArchState, double> Spanned(double still)
        => Beside(Own(Length(
            Property.Of(static (ArchState state) => state.Span, (state, span) => state.Spanned(still, (held, foot) => held.Reaching(span, foot))),
            state => state.Arch.Row.Rail.IsSome ? OnCurve(state.Span)
                : Scale.Length.Within(Limit.Of(Narrowest * state.Metre, ArchReason.SpanClosed), still is 0.5 ? s_maximumDistance : double.PositiveInfinity) with {
                    Detents = Shared(state, "Span of {0}", static other => other.Length),
                })), still);

    private static Property<ArchState, double> Headed(double still)
        => Beside(Own(Ruled(
            Property.Of(static (ArchState state) => state.Heading, (state, heading) => state.Spanned(still, (held, foot) => held.Headed(heading, foot))),
            static _ => Scale.Angle with { Curve = new ScaleCurve.Periodic(double.Tau), Low = -double.Pi })), still);

    public static Property<ArchState, double> Span { get; } = Spanned(0d);

    public static Property<ArchState, double> BothFeet { get; } = Spanned(0.5);

    public static Property<ArchState, double> Heading { get; } = Headed(0d);

    public static Seq<(Property<ArchState, double> Span, Property<ArchState, double> Heading)> Feet { get; } =
        [(Span, Heading), (BothFeet, Headed(0.5)), (Spanned(1d), Headed(1d))];

    public static Property<ArchState, double> Ramp { get; } = Length(
        Property.Of(static (ArchState state) => state.Ramp, static (state, ramp) => state.Shaped(state.Arch.Shape with { Slope = ramp / state.Span })) with {
            Help = "Height of the right foot above the left. A negative length lifts the left foot",
        },
        static _ => Scale.Length.Within(0d, s_maximumDistance) with { Signed = true, Detents = [new(0d, "Feet level")] });

    internal static Property<ArchState, double> Springing(bool left) {
        double Height(ArchState state, bool start) => state.Arch.Stilt + double.Max(0d, start ? -state.Ramp : state.Ramp);
        return Own(Length(new Property<ArchState, double>(new Key.Position(left ? 0u : 1u).Under(Ramp.Key), left ? "Left foot" : "Right foot", state => Height(state, left)) {
            Write = Some<Func<ArchState, double, Fin<ArchState>>>((state, height) => {
                double still = Height(state, !left);
                return state.Fitted(state.Arch with {
                    Shape = state.Arch.Shape with { Slope = (left ? still - height : height - still) / state.Span },
                    Stilt = double.Min(still, height),
                });
            }),
        }, state => Scale.Length.Above(Limit.Of(0d, ArchReason.FeetSunk)) with {
            Detents = new Detent(Height(state, !left), "Feet level").Cons(Courses(state)),
        }));
    }

    private static Seq<Detent> Courses(ArchState state) => state.CourseMarks.Map(static at => new Detent(at, "Wall course"));

    public static Property<ArchState, double> Stilt { get; } = Length(
        Property.Of(static (ArchState state) => state.Arch.Stilt, static (state, stilt) => state.Fitted(state.Arch with { Stilt = stilt })) with {
            Key = new Key.Named("SideHeight"),
            Name = "Side height",
            Help = "Height from the floor to the lower foot",
        },
        static state => Scale.Length.Above(Limit.Of(0d, ArchReason.FeetSunk)) with {
            Detents = new Detent(0d, "On the floor")
                .Cons(Courses(state) + Shared(state, "Feet of {0}", other => other.Stilt > 0d ? (other.Foot(other.Ramp >= 0d) - state.Arch.Span.Frame.Origin) * state.Arch.Up : 0d)),
        });

    public static Property<ArchState, double> Tilt { get; } = Own(Ruled(
        Property.Of(static (ArchState state) => state.Tilt, static (state, tilt) => state.Arch.Span.Tilted(tilt).Bind(span => state.Fitted(state.Arch with { Span = span }))),
        static _ => Scale.Angle.Within(Limit.Of(0d, ArchReason.FlatOnFloor), Limit.Of(double.Pi, ArchReason.FlatOnFloor)) with {
            Detents = toSeq(Range(0, 13)).Map(static step => new Detent(step * double.Pi / 12d, step switch { 6 => "Plumb", 0 or 12 => "Flat", _ => "" })).Strict(),
        }));

    public static Property<ArchState, int> Bays { get; } = Ruled(
        Property.Of(static (ArchState state) => state.Bays, static (state, bays) => state.Arch.Rowed(state.Arch.Row with { Bays = bays }).Map(state.With)) with {
            Key = new Key.Named("Arches"),
            Name = "Arches",
            Help = "Arches in the row",
        },
        static state => Scale.Count.Within(Limit.Of(1d, ArchReason.NoArch), Limit.Of(state.Arch.RowCapacity, ArchReason.TooManyArches)));

    public static Property<ArchState, double> Pier { get; } = Length(
        Property.Of(static (ArchState state) => state.Pier, static (state, pier) => state.Arch.Rowed(state.Arch.Row with { Piers = Paced(state.Arch, pier) }).Map(state.With)),
        static state => {
            (double least, double meeting) = (state.Arch.PierLimit, state.Arch.PierMeeting);
            return Scale.Length.Above(least > 0d ? Limit.Of(least, ArchReason.RingsOverlap) : Limit.Of(0d, ArchReason.PierUnmeasured)) with {
                Detents = [new(meeting, meeting > 0d ? "Rings meet" : "Feet meet"), .. meeting > least ? Seq(new Detent(least, least > 0d ? "Openings meet" : "Feet meet")) : [], new(state.Span / 4d, "Quarter of the span"), new(state.Span / 2d, "Half the span")],
            };
        });

    public static Property<ArchState, bool> OneSpringer { get; } = Property.Of(static (ArchState state) => state.Arch.Row.SharesSpringers,
        static (state, shared) => state.Arch.Rowed(state.Arch.Row with { SharesSpringers = shared }).Map(state.With)) with {
        Key = new Key.Named(nameof(OneSpringer)),
        Name = "One springer",
        Help = "Over a pier narrower than the rings beside it, one stone cut to a point carries both arches. Off, a joint stands on the line between them",
    };

    [Description("Width of the opening before a pier. It moves the pier, and all others stay where they are")]
    public static Property<ArchState, double> PierPlace(int bay)
        => Own(Length(new Property<ArchState, double>(new Key.Ordinal((uint)bay).Under(new Key.Named(nameof(PierPlace))), "Opening", state => state.Arch.Stood.At(bay).Map(static held => held.Length)) {
            Write = Some<Func<ArchState, double, Fin<ArchState>>>((state, width) => state.Arch.Stood.At(bay).ToFin(Fault.Of(ArchReason.NoArch, bay))
                .Bind(held => state.Arch.Shifted(bay, width - held.Length)).Map(state.With)),
        }, state => {
            (double both, double least) = (state.Arch.Stood.Skip(bay).Take(2).Sum(static held => held.Length), Narrowest * state.Metre);
            return Scale.Length.Within(Limit.Of(least, ArchReason.SpanClosed), Limit.Of(both - least, ArchReason.SpanClosed)) with { Detents = [new(both / 2d, "Both openings alike")] };
        }));

    private static Seq<double> Paced(Arch arch, double pier)
        => arch.Row.Piers.IsEmpty ? [pier] : arch.Row.Piers.Map((width, index) => index == arch.PierBay % arch.Row.Piers.Count ? pier : width).Strict();

    public static Property<ArchState, string> Piers { get; } = new(new Key.Named(nameof(Piers)), nameof(Piers), static state =>
        LocalText.Culture.WithDigits(string.Join(", ", (state.Arch.Row.Piers.IsEmpty ? [state.Pier] : state.Arch.Row.Piers).Map(static pier => pier.ToString("0.######", CultureInfo.InvariantCulture))))) {
        Help = "Widths of the piers in order, repeated along the row. A number is in the units of the document, any other length names its own",
        Domain = static _ => new Domain<string>.Text(new TextRules { Placeholder = "0.6, 60cm, 2'6\"" }),
        Write = Some<Func<ArchState, string, Fin<ArchState>>>(static (state, text) => Widths(state, text, [',', ';', '،', '؛']).BindFail(_ => Widths(state, text, []))
            .Bind(piers => state.Arch.Rowed(state.Arch.Row with { Piers = piers })).Map(state.With)),
    };

    private static Fin<Seq<double>> Widths(ArchState state, string text, char[] marks)
        => toSeq(text.Split(marks, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)).Traverse(width =>
            UnitText.ParseNumber(width).RunSafe().BindFail(_ => UnitText.ParseLength(width, LengthUnit.Meters).Map(length => Quantities.As(length, LengthUnit.Meters) / state.Metres).RunSafe())).As();

    // --- [STONES]

    public static double Around(ArchState state) => state.Arch.Shape.Profile.Bedding.TotalLength * state.Span;

    private static double Available(ArchState state) => state.Arch.Section.Map(section => section.Available * state.Span).IfNone(() => Around(state));

    private static Limit Widest(ArchState state, double taper) {
        double thickest = double.Min(state.Arch.Shape.Profile.Thickest * state.Span, s_maximumDistance);
        double room = state.Arch.FootLimit / taper;
        return room < thickest ? Limit.Of(room, ArchReason.RingsOverlap) : Limit.Of(thickest, MasonryReason.HollowPassed);
    }

    public static Property<ArchState, double> Ring { get; } = Length(
        Property.Of(static (ArchState state) => state.Ring, static (state, ring) => state.Fitted(state.Arch with {
            Ring = ring is 0d ? None : Some(state.Stone with { Crown = ring }),
        })),
        static state => Scale.Length.Within(Limit.Of(0d, ArchReason.NoStones), Widest(state, state.Stone.Taper))
            with { Detents = new Detent(0d, "A line").Cons(ThrustSolutions.KnownPlaces(state)) });

    public static Property<ArchState, double> Foot { get; } = Length(
        Stone(static ring => ring.Foot, static (ring, foot) => ring with { Taper = foot / ring.Crown }),
        static state => Scale.Length.Within(Limit.Of(state.Ring / 4d, MasonryReason.FootBreaks), Widest(state, 1d)) with {
            Detents = [new(state.Ring, "As at the crown"), new(1.5 * state.Ring, "Half as thick again")],
        });

    public static Property<ArchState, double> Depth { get; } = Length(
        Stone(static ring => ring.Depth) with { Write = Some<Func<ArchState, double, Fin<ArchState>>>(static (state, depth) => state.Arch.Deepened(depth).Bind(state.Fitted)) },
        static state => Scale.Length.Within(Limit.Of(Thinnest(state) + state.Stone.Orders.Map(static order => -order.Kind.Projection).Max(0d), ArchReason.DepthClosed), s_maximumDistance) with {
            Signed = true,
            Detents = Shared(state, "Depth of {0}", static other => other.Depth)
                + state.Arch.Wall.Map(static wall => new Detent(wall.Depth, "Wall thickness")).ToSeq(),
        });

    public static Property<ArchState, int> StoneCount { get; } = Ruled(
        Stone(static ring => ring.Count) with { Key = new Key.Named(nameof(StoneCount)), Name = "Stone count" },
        static state => Stones(state, state.Stone));

    private static Scale Stones(ArchState state, ArchRing ring) {
        double fits = double.Floor(Available(state) / double.Max(Thinnest(state), 2.5 * ring.Joint));
        return (ring.Keystone
            ? Scale.Count.Within(Limit.Of(3d, MasonryReason.KeystoneAlone),
                Limit.Of(double.Clamp(2d * double.Floor((fits - 1d) / 2d) + 1d, 3d, ArchRing.MaximumStones), MasonryReason.StonesThin)) with { Step = 2d }
            : Scale.Count.Within(Limit.Of(1d, MasonryReason.NoStone), Limit.Of(double.Clamp(fits, 1d, ArchRing.MaximumStones), MasonryReason.StonesThin))) with { Origin = 1d };
    }

    public static Property<ArchState, double> Joint { get; } = Length(
        Stone(static ring => ring.Joint),
        static state => Scale.Length.Within(0d, Limit.Of(Available(state) / (2.5 * state.Stone.Count), MasonryReason.JointsWide)));

    // --- [RINGS]

    private static double Thinnest(ArchState state) => 0.05 * state.Metre;

    internal static Property<ArchState, double> OrderDepth(int index)
        => Length(new Property<ArchState, double>(new Key.Ordinal((uint)index).Under(Depth.Key), LocalText.Of("Order {0}", LocalText.Culture.Figure(index + 1)).Local,
            state => state.Arch.Ring.Bind(ring => ring.Orders.At(index).Map(order => order.Depth.IfNone(ring.Depth)))) {
            Help = "Depth to the back of this order. Set it to the full depth to follow the arch",
            Write = Some<Func<ArchState, double, Fin<ArchState>>>((state, depth) => state.Fitted(state.Arch with {
                Ring = state.Arch.Ring.Map(ring => ring with {
                    Orders = ring.Orders.Map((order, place) =>
                    place == index ? order with { Depth = Some(depth).Filter(value => value < ring.Depth) } : order).Strict()
                }),
            })),
        }, state => Scale.Length.Within(Limit.Of(0d, ArchReason.DepthClosed) with { Excluded = true }, Limit.Of(state.Depth, ArchReason.OrdersDeep)) with {
            Detents = [new(state.Depth, "Full depth")],
        });

    private static Seq<ArchOrder> Orders(ArchRing ring, RingOrders orders) {
        Seq<ArchOrder> laid = orders.Laid;
        return laid.Map((order, index) => {
            bool Same(ArchOrder other) => other.Kind with { Projection = order.Kind.Projection } == order.Kind;
            int prior = laid.Take(index).Filter(Same).Count;
            return order with { Depth = ring.Orders.Filter(Same).At(prior).Bind(static held => held.Depth) };
        }).Strict();
    }

    private static Property<ArchState, T> Laid<T>(Expression<Func<RingOrders, T>> member, bool pulled = false) where T : notnull
        => Property.Of(member).Under<ArchState>(static state => state.Arch.Ring.Map(RingOrders.Of),
            (state, orders) => state.Fitted(state.Arch with {
                Ring = state.Arch.Ring.Map(ring => ring with { Orders = Orders(ring, orders), Crown = pulled ? RingOrders.Thickness(ring, orders.Laid) : ring.Crown }),
            }));

    [Description("A count of orders as it is pulled out of a ring, which grows by bricks as thick as it has. A typed count shares out the thickness the ring has")]
    private static Property<ArchState, int> Pulled(Expression<Func<RingOrders, int>> member, Func<RingOrders, int, RingOrders> counted, Func<ArchState, Limit> most) {
        Property<ArchState, int> laid = Laid(member, pulled: true);
        return Beside(Ruled(laid, state => {
            RingOrders orders = RingOrders.Of(state.Stone);
            (double rest, double pace) = RingOrders.Reach(state.Stone, count => counted(orders, count));
            Limit room = Widest(state, state.Stone.Taper);
            double now = laid.Read(state).IfNone(1);
            return Scale.Count.Within(1d, Seq(
                room with { At = double.Max(now, double.Floor((room.At - rest) / pace + ArchProfile.Tolerance)) },
                Limit.Of(double.Max(now, double.Floor(now * state.Arch.RowCapacity / state.Bays)), ArchReason.TooManyArches),
                most(state)).Reduce(static (one, next) => next.At < one.At ? next : one));
        }), 0.5d);
    }

    private static Limit Recess(ArchState state)
        => RingOrders.Of(state.Stone).RingStep is > 0d and var step
            ? Limit.Of(1d + double.Max(0d, double.Floor((state.Stone.Depth - Thinnest(state)) / step)), ArchReason.OrdersDeep) : (Limit)double.PositiveInfinity;

    private static double Headers(ArchState state) => double.Max(1d, double.Floor((state.Stone.Crown + state.Stone.Joint) / (Thinnest(state) + state.Stone.Joint)));

    public static Property<ArchState, int> Rings { get; } = Ruled(Laid(static orders => orders.Rings), static state => {
        (Limit deep, double thick) = (Recess(state), double.Max(1d, double.Floor(Headers(state) / RingOrders.Of(state.Stone).HeadersDeep)));
        return Scale.Count.Within(1d, deep.At < thick ? deep : Limit.Of(thick, MasonryReason.RingsThin));
    });

    public static Property<ArchState, int> RingsOut { get; } = Pulled(static orders => orders.Rings, static (orders, count) => orders with { Rings = count }, Recess);

    public static Property<ArchState, double> RingStep { get; } = Length(Laid(static orders => orders.RingStep), static state =>
        Scale.Length.Within(0d, Limit.Of(double.Max(0d, state.Stone.Depth - Thinnest(state)) / int.Max(1, RingOrders.Of(state.Stone).Rings - 1), ArchReason.OrdersDeep)));

    public static Property<ArchState, int> HeadersDeep { get; } = Ruled(Laid(static orders => orders.HeadersDeep), static state =>
        Scale.Count.Within(1d, Limit.Of(double.Max(1d, double.Floor(Headers(state) / RingOrders.Of(state.Stone).Rings)), MasonryReason.RingsThin)));

    public static Property<ArchState, int> HeadersOut { get; } = Pulled(static orders => orders.HeadersDeep, static (orders, count) => orders with { HeadersDeep = count },
        static _ => double.PositiveInfinity);

    public static Property<ArchState, bool> WholeBricks { get; } = Laid(static orders => orders.WholeBricks);

    public static Property<ArchState, bool> EdgeStrip { get; } = Laid(static orders => orders.EdgeStrip);

    public static Property<ArchState, bool> StripOut { get; } = Beside(Laid(static orders => orders.EdgeStrip, pulled: true), 0.5d);

    [Description("The most of a part of the ring, from what the ring has left to grow by")]
    private static Limit Room(ArchState state, Func<double, double> most) {
        Limit widest = Widest(state, state.Stone.Taper);
        return widest with { At = most(widest.At - state.Ring) };
    }

    public static Property<ArchState, double> CourseHeight { get; } = Length(Stone(static ring => ring.CourseHeight), static state =>
        Scale.Length.Above(0d) with {
            Detents = [new(0d, "None"), new(Around(state) / state.Stone.Count, "As thick as a stone"),
            .. state.Courses.Map(static course => new Detent(double.Abs(course.Pitch), "Wall course")).ToSeq()]
        });

    public static Property<ArchState, bool> JambsFollow { get; } = Stone(static ring => ring.JambsFollow);

    public static Property<ArchState, double> ToothedEdge { get; } = Ruled(Laid(static orders => orders.ToothedEdge), static _ =>
        Scale.Percent.Within(0d, Limit.Of(1d, ArchReason.DepthClosed) with { Excluded = true }) with { Detents = [new(0d, "None"), new(0.25, "A quarter"), new(0.5, "Half")] });

    public static Property<ArchState, int> Chequer { get; } = Ruled(Laid(static orders => orders.Chequer, pulled: true), static state => {
        RingOrders orders = RingOrders.Of(state.Stone);
        return Scale.Count.Within(0d, Room(state, wide => orders.Chequer + double.Max(0d, double.Floor(wide / ((orders.Header + state.Stone.Joint) * int.Max(1, orders.Rings - 1))))));
    });

    public static Property<ArchState, ScreenLay> Screen { get; } = new(new Key.Named(nameof(Screen)), nameof(Screen), static state => state.Arch.Ring.Map(static ring =>
        ring.Screen.Map(static screen => screen.Closed ? ScreenLay.Closed : ScreenLay.Chequer).IfNone(ScreenLay.None))) {
        Help = "Bricks laid level across the opening under the ring",
        Domain = static _ => new Domain<ScreenLay>.Offered(toSeq(ScreenLay.Items)),
        Write = Some<Func<ArchState, ScreenLay, Fin<ArchState>>>(static (state, lay) => state.Fitted(state.Arch with { Ring = state.Arch.Ring.Map(ring => ring with { Screen = lay.Laid(ring) }) })),
    };

    public static Property<ArchState, double> ScreenBack { get; } = Length(new Property<ArchState, double>(new Key.Named(nameof(ScreenBack)), "Screen behind the face",
        static state => state.Arch.Ring.Bind(static ring => ring.Screen).Map(static screen => screen.Back)) {
        Write = Some<Func<ArchState, double, Fin<ArchState>>>(static (state, back) => state.Fitted(state.Arch with { Ring = state.Arch.Ring.Map(ring => ring with { Screen = ring.Screen.Map(screen => screen with { Back = back }) }) })),
    }, static state => {
        double deepest = double.Max(0d, state.Stone.Depth - state.Stone.Screen.Map(static screen => screen.Depth).IfNone(0d));
        return Scale.Length.Within(0d, Limit.Of(deepest, ArchReason.OrdersDeep)) with { Detents = [new(0d, "Level with the wall"), new(deepest / 2d, "In the middle"), new(deepest, "At the back")] };
    });

    public static Property<ArchState, RingBack> Back { get; } = Laid(static orders => orders.Back, pulled: true) with {
        Name = "Behind the rings",
        Domain = static _ => new Domain<RingBack>.Offered(toSeq(RingBack.Items)),
    };

    public static Property<ArchState, double> BackWidth { get; } = Length(Laid(static orders => orders.BackWidth, pulled: true) with { Name = "Width behind the rings" }, static state => {
        RingOrders orders = RingOrders.Of(state.Stone);
        double header = orders.Header;
        return Scale.Length.Within(Limit.Of(Thinnest(state) / 5d, ArchReason.DepthClosed), Room(state, wide => wide + orders.BackWidth)) with { Detents = [new(header / 2d, "One brick"), new(header, "Two bricks")] };
    });

    public static Property<ArchState, double> BackProud { get; } = Length(Laid(static orders => orders.BackProud) with { Name = "Out of the wall" }, static state => {
        double header = RingOrders.Of(state.Stone).Header;
        return Scale.Length.Above(0d) with { Detents = [new(0d, "Level with the wall"), new(header / 2d, "Quarter of a brick"), new(header, "Half a brick")] };
    });

    public static Property<ArchState, double> LevelCourses { get; } = Ruled(Stone(static ring => ring.Level), static _ =>
        Scale.Percent.Within(0d, Limit.Of(1d, MasonryReason.CoursesLevel) with { Excluded = true }) with { Detents = [new(0d, "None"), new(1d / 3d, "The lowest third")] }) with {
        Key = new Key.Named(nameof(LevelCourses)),
        Help = "Share of the rise laid in level courses that step out before the joints start to tilt",
    };

    private static Seq<(double Share, double Station)> Levels(ArchState state)
        => state.Arch.Standard.Bind(static bay => bay.Section).Map(static section => section.LevelCourses).IfNone([]);

    [Description("Whole courses that lie level from the foot up. A share typed for them can end within one")]
    public static Property<ArchState, int> CoursesUp { get; } = Beside(Ruled(
        new Property<ArchState, int>(LevelCourses.Key, LevelCourses.Name, static state => state.Arch.Ring.Map(ring =>
            Levels(state).Filter(level => level.Share <= ring.Level + ArchProfile.Tolerance).Count)) {
            Write = Some<Func<ArchState, int, Fin<ArchState>>>(static (state, courses) => state.Fitted(state.Arch with {
                Ring = state.Arch.Ring.Map(ring => ring with { Level = courses > 0 ? Levels(state).At(courses - 1).Map(static level => level.Share).IfNone(ring.Level) : 0d }),
            })),
        },
        static state => Scale.Count.Within(0d, Limit.Of(Levels(state).Count, MasonryReason.CoursesLevel))), 0.5d);

    public static Domain<double>.Measured Skewback { get; } = new(
        Scale.Angle.Within(Limit.Of(double.Pi / 4d, MasonryReason.AbutmentFlat), Limit.Of(17d * double.Pi / 36d, MasonryReason.AbutmentSteep)) with {
            Detents = [new(double.Pi / 3d, "Equilateral")],
        });

    public static Property<ArchState, double> Slope { get; } = Stone(static ring => ring.Slope) with { Domain = static _ => Skewback };

    public static Property<ArchState, bool> Keystone { get; } = Stone(static ring => ring.Keystone) with {
        Write = Some<Func<ArchState, bool, Fin<ArchState>>>(static (state, keyed) => state.Fitted(state.Arch with {
            Ring = state.Arch.Ring.Map(ring => ring with {
                Keystone = keyed,
                Count = keyed
                    ? (int)Stones(state, ring with { Keystone = true }).Nearest(ring.Count | 1).At : ring.Count,
            }),
        })),
    };

    public static Property<ArchState, double> KeyProjection { get; } = Length(
        Stone(static ring => ring.KeyProjection) with {
            Write = Some<Func<ArchState, double, Fin<ArchState>>>(static (state, height) =>
                (state.Stone.Keystone ? state : Keystone.Written(state, value: true)).Bind(keyed => keyed.Fitted(keyed.Arch with {
                    Ring = keyed.Arch.Ring.Map(ring => ring with { Projection = height / ring.Crown }),
                }))),
        },
        static state => {
            double limit = state.Arch.Section.Map(section => double.Max(0d, section.KeystoneLimit * state.Span - state.Ring)).IfNone(double.PositiveInfinity);
            Seq<Detent> places = Seq(
                new Detent(0d, "Level with the ring"),
                new Detent(state.Ring / 4d, "Quarter of the ring"),
                new Detent(state.Ring / 2d, "Half the ring")).Filter(mark => mark.At <= limit).Strict();
            return Scale.Length.Within(Limit.Of(0d, MasonryReason.KeystoneSunk), Limit.Of(double.Min(limit, s_maximumDistance), MasonryReason.HollowPassed)) with {
                Detents = places,
            };
        });

    public static Property<ArchState, double> KeyDrop { get; } = Length(
        Stone(static ring => ring.KeyDrop, static (ring, drop) => ring with { Drop = drop / ring.Crown }),
        static state => Scale.Length.Within(0d, Limit.Of(state.Ring, MasonryReason.KeystoneHangs)) with { Detents = [new(0d, "Level with the others"), new(state.Ring / 4d, "Quarter of the ring")] });

    public static Property<ArchState, double> KeyProud { get; } = Length(Stone(static ring => ring.KeyProud), static state =>
        Scale.Length.Above(0d) with { Detents = [new(0d, "Level with the wall"), new(state.Ring / 4d, "Quarter of the ring")] });

    public static Property<ArchState, int> KeySteps { get; } = Ruled(Stone(static ring => ring.KeySteps), static state =>
        Scale.Count.Within(0d, Limit.Of(int.Max(0, state.Stone.Count / 2 - 1), MasonryReason.KeystoneAlone)));

    private static readonly Scale s_keyWidths = new(new Notation.Number { Suffix = " ×" }) {
        Low = Limit.Of(0.5, MasonryReason.KeystoneNarrow), High = Limit.Of(2d, MasonryReason.KeystoneWide), Step = 0.05,
        Detents = [new(1d, "As the others"), new(1.5, "Half as wide again")],
    };

    public static Property<ArchState, double> KeyWidth { get; } = Ruled(Stone(static ring => ring.KeyWidth), static _ => s_keyWidths);

    public static Domain<ArcCorner>.Offered Corners { get; } = new(toSeq(ArcCorner.Items));

    public static Property<ArchState, ArcCorner> Corner { get; } = Stone(static ring => ring.Corner) with { Domain = static _ => Corners };

    private static Scale Jambs(ArchState state, double share, double opposite = 0d)
        => Scale.Angle.Within(
            Limit.Of(double.Max(-double.Pi / 3d, double.Atan2(share * (0.1 * state.Metre - state.Span)
                - state.Stone.Depth * double.Tan(opposite), state.Stone.Depth)), ArchReason.JambsCross),
            Limit.Of(double.Pi / 3d, ArchReason.JambLevel)) with {
            Detents = new Detent(0d, "Square").Cons(opposite is 0d
                ? []
                : Seq(new Detent(-opposite, "Skew, jambs parallel"), new Detent(opposite, "Splay, jambs alike"))),
        };

    public static (Property<ArchState, double> Single, Property<ArchState, double> Paired) Jamb(Expression<Func<ArchRing, double>> member, Func<ArchRing, double> opposite)
        => (Ruled(Stone(member), state => Jambs(state, 1d, opposite(state.Stone))),
            Beside(Ruled(Stone(member, static (ring, angle) => ring with { LeftJamb = angle, RightJamb = angle }), static state => Jambs(state, 0.5)), 0.5));

    public static Property<ArchState, bool> Thrust { get; } = Property.Of(static (ArchState state) => state.Thrust);
}
