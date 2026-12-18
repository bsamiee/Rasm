using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Arches.Widgets;

// --- [PROPERTIES] ----------------------------------------------------------------------

internal static class ArchGuides {

    public static Handle Incremented(WidgetState<ArchState> state, Handle handle) {
        return handle.Grip.Input switch {
            PartInput.Hold { Drag.Motions: [.., { By: Bound<double> { Domain: Domain<double>.Measured { Scale: var scale } } }] } hold => Ruled(hold, scale),
            _ => handle,
        };

        Handle Ruled(PartInput.Hold hold, Scale scale) {
            ArchIncrements choice = state.Value.Increments;
            bool length = scale.Notation is Notation.Spatial;
            Seq<Graduation> divisions = scale.Notation switch {
                Notation.Spatial => choice.Lengths(state.Units, state.Value.Span),
                Notation.Angle => Graduation.Angular(state.Document),
                _ => handle.Graduations.IsEmpty && scale.Step is > 0d and var step
                    ? [new Graduation(step, scale.Notation)] : handle.Graduations,
            };
            return handle with {
                Graduations = divisions,
                Grip = handle.Grip with { Input = hold with { Drag = hold.Drag with { GridSnap = length, Ruling = Some((divisions, choice.Enabled)) } } },
            };
        }
    }

    // --- [VALUES]

    private static Property<ArchState, double> Length(Property<ArchState, double> value, Func<ArchState, Scale> scale)
        => Ruled(value, state => scale(state) with { Whole = Some(state.Span) }).Rescaled(static state => state.Metres);

    private static Property<ArchState, T> Ruled<T>(Property<ArchState, T> value, Func<ArchState, Scale> scale) where T : notnull
        => value with { Domain = state => new Domain<T>.Measured(scale(state)) };

    private static Property<ArchState, T> Stone<T>(Expression<Func<ArchRing, T>> member) where T : notnull {
        Property<ArchState, T> property = Property.Of(static (ArchState state) => state.Arch.Ring, member);
        return property with { Write = property.Write.Map<Func<ArchState, T, Fin<ArchState>>>(static write =>
            (state, value) => write(state, value).Bind(next => state.Fitted(next.Arch))) };
    }

    private static Property<ArchState, T> Own<T>(Property<ArchState, T> value) where T : notnull
        => value.Under<ArchState>(static state => state.Touched ? Some(state) : None, static (_, next) => next) with {
            Write = value.Write.Map<Func<ArchState, T, Fin<ArchState>>>(static write => (state, next) => state.Touched ? write(state, next) : state),
        };

    private static Property<ArchState, T> Beside<T>(Property<ArchState, T> value, double still) where T : notnull
        => value with { Key = still is 0d ? value.Key : new Key.Ordinal((uint)(2d * still)).Under(value.Key) };

    private static Seq<Landmark> Shared(ArchState state, string word, Func<Arch, double> at)
        => state.Beside.Map((other, index) => new Landmark(at(other), $"{other.Shape.Type.Title} {word}") { Of = new Key.Ordinal((uint)index) })
            .Filter(static mark => mark.At > 0d).Strict();

    // --- [SHAPE]

    private const double Narrowest = 0.3;

    private static readonly double s_maximumDistance = double.Sqrt(double.MaxValue);

    private static Scale Rises(ArchState state) {
        Scale rises = state.Reach.Map(reach => reach.Rescaled(state.Span))
            .IfNone(() => state.Arch.Row.Rail.IsSome ? OnCurve(double.Abs(state.Rise)) with { Signed = true }
                : Scale.Length.Above(Limit.Of(Narrowest * state.Metre * double.Abs(state.Arch.Shape.Rise), ArchReason.SpanFollows)) with { Signed = true });
        return rises with {
            High = double.IsPositiveInfinity(rises.High) && state.Arch.Shape.Profile.Foiled ? s_maximumDistance : rises.High,
            Landmarks = rises.Landmarks + (state.Arch.Plumb && state.Type.Focus.IsNone && !state.Arch.Shape.Profile.Foiled
                ? Shared(state, "crown", other => other.Plumb ? (other.Top - state.Arch.Facing.Origin) * state.Arch.Up : 0d)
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
        => state.Type.Own.Map(own => own.Rescaled(state.Span)).Bind(own => RadiusOn(state, rises, own, index));

    private static Option<Property<ArchState, double>> RadiusOn(ArchState state, Scale rises, Scale own, int index) {
        ArchShape shape = state.Arch.Shape;
        double span = state.Span;
        double At(double height) {
            ArchProfile profile = new ArchShape(shape.Type, shape.Crown, shape.Lobes, height / span).Profile;
            return profile.Arcs.At(index).Map(static arc => arc.Radius)
                .IfNone(() => profile.Line is ProfileLine.Struck { TangentEnd.IsSome: true } ? double.PositiveInfinity : profile.Arcs[^1].Radius) * span;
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
            Landmarks = rises.Landmarks.Filter(mark => mark.At >= start && mark.At <= end)
                .Map(mark => mark with { At = At(mark.At) }).Filter(static mark => double.IsFinite(mark.At)).Strict(),
        };
        Fin<ArchState> Risen(ArchState held, double radius) {
            double limit = double.IsFinite(end) ? end.At : double.Max(anchor, 2d * radius + span);
            double Edge(double distance) => double.Min(At(distance), double.MaxValue) - radius;
            (double from, double to) = (radius < radiusAtAnchor) == (low.At < high.At) ? (start.At, anchor) : (anchor, limit);
            return radius.AlmostEqualRelative(radiusAtAnchor, ArchProfile.Tolerance) ? held
                : Brent.TryFindRoot(Edge, from, to, ArchProfile.Tolerance * span, 100, out double height)
                    ? held.Shaped(new ArchShape(shape.Type, held.Crown, held.Lobes, double.CopySign(height / span, held.Rise)))
                    : Fault.Of(ArchReason.RadiusMissed, radius);
        }

        return offered ? Some(Own(Length(new Property<ArchState, double>(new Key.Ordinal((uint)index).Under(Rise.Key), "Radius",
            held => held.Arch.Shape.Profile.Arcs.At(index).Map(arc => arc.Radius * held.Span)) { Write = Some(Risen) }, _ => radii))) : None;
    }

    public static Property<ArchState, ArchType> Type { get; } =
        Property.Of(static (ArchState state) => state.Type, static (state, type) =>
            state.Shaped(state.Arch.Shape.Taking(type)).Map(next => next with { Relatives = state.Relatives.Map(_ => type.Family) })) with {
            Domain = static state => new Domain<ArchType>.Offered(state.Family.Types),
        };

    public static Property<ArchState, ArchFamily> Family { get; } =
        Property.Of(static (ArchState state) => state.Family, static (state, family) => state with { Relatives = Some(family), MenuRow = 0 });

    public static Property<ArchState, ArchCrown> Crown { get; } =
        Property.Of(static (ArchState state) => state.Crown, static (state, crown) => state.Shaped(state.Arch.Shape.Crowned(crown))) with {
            Domain = static state => new Domain<ArchCrown>.Offered(state.Type.Crowns),
        };

    public static Domain<int>.Measured LobeCount { get; } = new(Scale.Count.Within(
        Limit.Of(2d, ArchReason.LobesFew), Limit.Of(ArchShape.MaximumLobes, ArchReason.LobesMany)));

    public static Property<ArchState, int> Lobes { get; } =
        Property.Of(static (ArchState state) => state.Lobes, static (state, lobes) => state.Shaped(state.Arch.Shape.Lobed(lobes))) with {
            Domain = static _ => LobeCount,
        };

    // --- [PLACE]

    private static Property<ArchState, double> Spanned(double still)
        => Beside(Own(Length(
            Property.Of(static (ArchState state) => state.Span, (state, span) => state.Spanned(still, (held, foot) => held.Reaching(span, foot))),
            state => state.Arch.Row.Rail.IsSome ? OnCurve(state.Span)
                : Scale.Length.Within(Limit.Of(Narrowest * state.Metre, ArchReason.SpanClosed), still is 0.5 ? s_maximumDistance : double.PositiveInfinity) with {
                Landmarks = Shared(state, "span", static other => other.Length),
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

    public static Property<ArchState, double> Stilt { get; } = Length(
        Property.Of(static (ArchState state) => state.Arch.Stilt, static (state, stilt) => state.Fitted(state.Arch with { Stilt = stilt })),
        static state => Scale.Length.Above(Limit.Of(0d, ArchReason.SpringingSunk)) with {
            Landmarks = new Landmark(0d, "On the floor")
                .Cons(Shared(state, "springing", other => other.Stilt > 0d ? (other.Facing.Origin - state.Arch.Span.Frame.Origin) * state.Arch.Up : 0d)),
        });

    public static Property<ArchState, double> Tilt { get; } = Own(Ruled(
        Property.Of(static (ArchState state) => state.Tilt, static (state, tilt) => state.Arch.Span.Tilted(tilt).Bind(span => state.Fitted(state.Arch with { Span = span }))),
        static _ => Scale.Angle.Within(Limit.Of(0d, ArchReason.FlatOnFloor), Limit.Of(double.Pi, ArchReason.FlatOnFloor)) with {
            Landmarks = toSeq(Range(0, 13)).Map(static step => new Landmark(step * double.Pi / 12d, step switch { 6 => "Plumb", 0 or 12 => "Flat", _ => "" })).Strict(),
        }));

    public static Property<ArchState, int> Bays { get; } = Ruled(
        Property.Of(static (ArchState state) => state.Bays, static (state, bays) => state.Arch.Rowed(state.Arch.Row with { Bays = bays }).Map(state.With)),
        static state => Scale.Count.Within(Limit.Of(1d, ArchReason.NoArch), Limit.Of(state.Arch.RowCapacity, ArchReason.TooManyBays)));

    public static Property<ArchState, double> Pier { get; } = Length(
        Property.Of(static (ArchState state) => state.Pier, static (state, pier) => state.Arch.Rowed(state.Arch.Row with { Pier = Some(pier) }).Map(state.With)),
        static state => {
            (Limit minimum, string meeting) = state.Arch.Ring.Map(static ring => (Limit.Of(2d * ring.Foot, ArchReason.RingsOverlap), "Rings meet"))
                .IfNone(((Limit)0d, "Springings meet"));
            return Scale.Length.Above(minimum) with {
                Landmarks = [new(minimum.At, meeting), new(state.Span / 4d, "Quarter of the span"), new(state.Span / 2d, "Half the span")],
            };
        });

    // --- [STONES]

    public static double Around(ArchState state) => 2d * state.Arch.Shape.Profile.Bedding.Length * state.Span;

    private static Limit Widest(ArchState state, double taper) {
        double thickest = double.Min(state.Arch.Shape.Profile.Thickest * state.Span, s_maximumDistance);
        return state.Arch.Row.Pier.Filter(_ => state.Bays > 1).Map(pier => pier / (2d * taper)).Filter(limit => limit < thickest)
            .Match(Some: limit => Limit.Of(limit, ArchReason.RingsOverlap), None: () => Limit.Of(thickest, ArchReason.HollowPassed));
    }

    public static Property<ArchState, double> Ring { get; } = Length(
        Property.Of(static (ArchState state) => state.Ring, static (state, ring) => state.Fitted(state.Arch with {
            Ring = ring == 0d ? None : Some(state.Stone with { Crown = ring }),
        })),
        static state => Scale.Length.Within(Limit.Of(0d, ArchReason.NoStones), Widest(state, state.Stone.Taper))
            with { Landmarks = new Landmark(0d, "A line").Cons(Standing.KnownPlaces(state)) });

    public static Property<ArchState, double> Foot { get; } = Length(
        Stone(static ring => ring.Foot) with {
            Write = Some<Func<ArchState, double, Fin<ArchState>>>(static (state, foot) => state.Fitted(state.Arch with {
                Ring = state.Arch.Ring.Map(ring => ring with { Foot = foot }),
            })),
        },
        static state => Scale.Length.Within(Limit.Of(state.Ring / 4d, ArchReason.FootBreaks), Widest(state, 1d)) with {
            Landmarks = [new(state.Ring, "As at the crown"), new(1.5 * state.Ring, "Half as thick again")],
        });

    public static Property<ArchState, double> Depth { get; } = Length(
        Stone(static ring => ring.Depth) with { Write = Some<Func<ArchState, double, Fin<ArchState>>>(static (state, depth) => state.Arch.Deepened(depth).Bind(state.Fitted)) },
        static state => Scale.Length.Within(Limit.Of(0.05 * state.Metre, ArchReason.DepthClosed), s_maximumDistance) with {
            Signed = true,
            Landmarks = Shared(state, "depth", static other => other.Ring.Map(static ring => ring.Depth).IfNone(0d))
                + state.Arch.Wall.Map(static wall => new Landmark(wall.Depth, "Wall thickness")).ToSeq(),
        });

    public static Property<ArchState, int> Count { get; } = Ruled(
        Stone(static ring => ring.Count),
        static state => Stones(state, state.Stone));

    private static Scale Stones(ArchState state, ArchRing ring) {
        double fits = double.Floor(Around(state) / double.Max(0.05 * state.Metre, 2.5 * ring.Joint));
        return (ring.Keystone
            ? Scale.Count.Within(Limit.Of(3d, ArchReason.KeystoneAlone),
                Limit.Of(double.Clamp(2d * double.Floor((fits - 1d) / 2d) + 1d, 3d, ArchRing.MaximumStones), ArchReason.StonesThin)) with { Step = 2d }
            : Scale.Count.Within(Limit.Of(1d, ArchReason.NoStone), Limit.Of(double.Clamp(fits, 1d, ArchRing.MaximumStones), ArchReason.StonesThin))) with { Origin = 1d };
    }

    public static Property<ArchState, double> Joint { get; } = Length(
        Stone(static ring => ring.Joint),
        static state => Scale.Length.Within(0d, Limit.Of(Around(state) / (2.5 * state.Stone.Count), ArchReason.JointsWide)));

    public static Domain<double>.Measured Skewback { get; } = new(
        Scale.Angle.Within(Limit.Of(double.Pi / 4d, ArchReason.AbutmentFlat), Limit.Of(17d * double.Pi / 36d, ArchReason.AbutmentSteep)) with {
            Landmarks = [new(double.Pi / 3d, "Equilateral")],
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
                (state.Stone.Keystone ? Fin.Succ(state) : Keystone.Written(state, true)).Bind(keyed => keyed.Fitted(keyed.Arch with {
                    Ring = keyed.Arch.Ring.Map(ring => ring with { KeyProjection = height }),
                }))),
        },
        static state => {
            double limit = state.Arch.Section.Map(section => double.Max(0d, section.KeystoneLimit * state.Span - state.Ring)).IfNone(double.PositiveInfinity);
            Seq<Landmark> places = Seq(
                new Landmark(0d, "Level with the ring"),
                new Landmark(state.Ring / 4d, "Quarter of the ring"),
                new Landmark(state.Ring / 2d, "Half the ring")).Filter(mark => mark.At <= limit).Strict();
            return Scale.Length.Within(Limit.Of(0d, ArchReason.KeystoneSunk), Limit.Of(double.Min(limit, s_maximumDistance), ArchReason.HollowPassed)) with {
                Landmarks = places,
            };
        });

    private static readonly Scale s_keyWidths = new(new Notation.Number { Suffix = " ×" }) {
        Low = Limit.Of(0.5, ArchReason.KeystoneNarrow), High = Limit.Of(2d, ArchReason.KeystoneWide), Step = 0.05,
        Landmarks = [new(1d, "As the others"), new(1.5, "Half as wide again")],
    };

    public static Property<ArchState, double> KeyWidth { get; } = Ruled(Stone(static ring => ring.KeyWidth), static _ => s_keyWidths);

    public static Domain<ArcCorner>.Offered Corners { get; } = new(toSeq(ArcCorner.Items));

    public static Property<ArchState, ArcCorner> Corner { get; } = Stone(static ring => ring.Corner) with { Domain = static _ => Corners };

    private static Scale Jambs(ArchState state, double share, double opposite = 0d)
        => Scale.Angle.Within(
            Limit.Of(double.Max(-double.Pi / 3d, double.Atan2(share * (0.1 * state.Metre - state.Span)
                - state.Stone.Depth * double.Tan(opposite), state.Stone.Depth)), ArchReason.JambsCross),
            Limit.Of(double.Pi / 3d, ArchReason.JambLevel)) with {
            Landmarks = new Landmark(0d, "Square").Cons(opposite is 0d
                ? []
                : Seq(new Landmark(-opposite, "Skew, jambs parallel"), new Landmark(opposite, "Splay, jambs alike"))),
        };

    public static (Property<ArchState, double> Single, Property<ArchState, double> Paired) Jamb(Expression<Func<ArchRing, double>> member, Func<ArchRing, double> opposite) {
        Property<ArchState, double> single = Ruled(Stone(member), state => Jambs(state, 1d, opposite(state.Stone)));
        Property<ArchState, double> paired = Beside(Ruled(single, static state => Jambs(state, 0.5)), 0.5) with {
            Write = Some<Func<ArchState, double, Fin<ArchState>>>(static (state, angle) => state.Fitted(state.Arch with {
                Ring = state.Arch.Ring.Map(ring => ring with { LeftJamb = angle, RightJamb = angle }),
            })),
        };
        return (single, paired);
    }

    public static Property<ArchState, bool> Thrust { get; } = Property.Of(static (ArchState state) => state.Thrust);

    // --- [RAILS]

    public static (Ray3d Ray, double Factor) CrownRay(Arch arch)
        => (new Ray3d(arch.Facing.Origin, arch.Span.Frame.YAxis), arch.Shape.Profile.Foiled ? arch.Shape.Profile.Rise / double.Abs(arch.Shape.Rise) : 1d);

    public static (Property<ArchState, double> Span, Property<ArchState, double> Heading, Plane Plan, Ray3d WallRay, double Share) FootPlace(
        ArchState state, double still, double side) {
        (Property<ArchState, double> span, Property<ArchState, double> heading) = Feet[(int)(2d * (state.Turned ? 1d - still : still))];
        ArchSpan springings = state.Draft.Map(static draft => draft.Span).IfNone(state.Arch.Span);
        Plane plan = springings.Plan(still);
        return (span, heading, new Plane(plan.Origin, side * plan.XAxis, side * plan.YAxis), new Ray3d(plan.Origin, side * springings.Frame.XAxis), side > 0d ? 1d - still : still);
    }

    public static (Ray3d Ray, Line Bar) StiltGuide(Arch arch) => (new Ray3d(arch.Span.Frame.Origin, arch.Up), new Line(arch.At(new(-0.44, 0d)), arch.At(new(0.44, 0d))));

    public static Option<(Plane Turning, double Radius)> TurnGuide(Arch arch)
        => arch.Span.Turning.Map(turning => (turning, double.Max(arch.Stilt + arch.Shape.Profile.Rise * arch.Length, arch.Length / 4d)));

    public static (Rail Bedding, Seq<Point3d> Silhouette, Plane Outward) RingGuide(Arch arch) {
        Plane outward = new(arch.Facing.Origin, -arch.Facing.ZAxis);
        Option<RingSection> section = arch.Section;
        Option<Arc> radial = section.Bind(static held => held.Aim).Map(focus => {
            Point3d center = arch.At(focus);
            Vector3d radius = arch.At(Strokes.Foot) - center;
            Plane swing = new(center, radius, Vector3d.CrossProduct(outward.ZAxis, radius));
            return new Arc(swing, radius.Length, 2d * double.Atan2(-Strokes.Foot.Real, -focus.Imaginary));
        });
        Rail bedding = radial.Filter(static arc => arc.IsValid).Match(Rail.Along, () =>
            new Rail(new Primitive.Path(arch.Shape.Profile.Bedding.Sampled().Map(at => (ScalarPoint)arch.At(at)).Strict()), 0d, 1d));
        Seq<Point3d> silhouette = section.Map(static held => held.Extrados(0d, 2d)).IfNone(() => arch.Shape.Profile.Line.Sampled()).Map(arch.At).Strict();
        return (bedding, silhouette, outward);
    }

    public static Ray3d FootRay(Arch arch, RingSection section, double station) {
        Point3d foot = arch.At(section.Bed(station).At);
        return new Ray3d(foot, arch.At(section.Outer(station)) - foot);
    }

    public static (Plane Plane, Point3d End) SlopeGuide(Arch arch, RingSection section) => (new Plane(arch.At(-Strokes.Foot), arch.Span.Frame.XAxis, arch.Up), arch.At(section.Outer(2d)));

    public static Seq<(Point3d Corner, Ray3d Ray, double Scale)> DepthGuides(Arch arch, RingSection section) {
        Func<Point3d, Point3d> back = arch.AtDepth(1d);
        return Seq(
            arch.At(new(section.Outer(0d).Real, -arch.Stilt / arch.Length)),
            arch.At(new(section.Outer(2d).Real, -arch.Stilt / arch.Length)),
            arch.At(section.Outer(1d)),
            arch.At(new(section.Inner(2d).Real, -arch.Stilt / arch.Length)),
            arch.At(new(section.Inner(0d).Real, -arch.Stilt / arch.Length)))
            .Map(corner => {
                Vector3d through = back(corner) - corner;
                return (corner, new Ray3d(corner, through / through.Length), through.Length);
            }).Strict();
    }

    public static (Plane Plane, Point3d Back) JambGuide(Arch arch, Point3d front, double side, double depth, double angle) {
        Vector3d away = side * arch.Span.Frame.XAxis;
        return (new Plane(front, arch.Inward, away), front + arch.Inward * depth + away * (depth * double.Tan(angle)));
    }

    private static readonly ICache<(Arch Arch, RingSection Section, double From, double To), Seq<(int Index, Rail Rail, Line Bed)>> s_jointRails =
        new ConcurrentLruBuilder<(Arch, RingSection, double, double), Seq<(int, Rail, Line)>>().WithCapacity(32).WithAtomicGetOrAdd().Build();

    public static Seq<(int Index, Rail Rail, Line Bed)> JointGuides(Arch arch, RingSection section, Scale scale)
        => s_jointRails.GetOrAdd((arch, section, scale.High.At, scale.Low.At), static key => JointGuides(key.Arch, key.Section, key.From, key.To));

    private static Seq<(int Index, Rail Rail, Line Bed)> JointGuides(Arch arch, RingSection section, double from, double least) {
        double adjustment = section.Ring.BeddingAdjustment;
        return section.Beds.Map(static (along, joint) => (Along: along, Joint: joint))
            .Filter(row => row.Joint > 0 && row.Joint < section.Ring.Count
                && !(section.Ring.Keystone && section.Middle.Exists(stone => row.Joint == stone || row.Joint == stone + 1)))
            .Choose(row => {
                int stones = int.Min(row.Joint, section.Ring.Count - row.Joint);
                double to = double.Max(least, stones - adjustment);
                return BedRail(arch, section, row.Along <= 1d, 2d * stones, adjustment, from, to)
                    .Map(rail => (row.Joint, rail, BedLine(arch, section, row.Along)));
            }).Strict();
    }

    private static Option<Rail> BedRail(Arch arch, RingSection section, bool left, double count, double adjustment, double from, double to) {
        double Station(double value) => left ? count / (value + adjustment) : 2d - count / (value + adjustment);
        (double start, double end) = (Station(from), Station(to));
        double low = double.Min(start, end);
        double high = double.Max(start, end);
        Seq<(double Value, Point3d At)> interior = section.Stations.Zip(section.Sections)
            .Filter(row => row.First > low + ArchProfile.Tolerance && row.First < high - ArchProfile.Tolerance)
            .Map(row => (count / (left ? row.First : 2d - row.First) - adjustment, arch.At(row.Second.Middle))).Strict();
        return Rail.Through(Seq((from, arch.At(section.Across(start).Middle)))
            + (start < end ? interior : interior.Rev()) + (to, arch.At(section.Across(end).Middle)));
    }

    private static Line BedLine(Arch arch, RingSection section, double station)
        => new(arch.At(section.Inner(station)), arch.At(section.Outer(station)));

    public static (Plane Plane, double Scale) StoneGuide(Arch arch, RingSection section, int stone) {
        (double from, double to) = section.Stones[stone];
        double station = (from + to) / 2d;
        (System.Numerics.Complex at, System.Numerics.Complex outward) = section.Bed(station);
        Point3d inside = arch.At(at);
        Point3d outside = arch.At(section.Outer(station, section.Raised(stone)));
        Vector3d radial = arch.At(at + outward) - inside;
        Vector3d along = Vector3d.CrossProduct(radial, arch.Facing.ZAxis);
        return (new Plane((inside + outside) / 2d, radial, along), inside.DistanceTo(outside) / (section.Ring.Crown * arch.Length));
    }

    public static Seq<(int Index, Rail Rail, Line Bed)> KeySideGuides(Arch arch, RingSection section, int middle) {
        (double low, double high) = (s_keyWidths.Low.At, s_keyWidths.High.At);
        double ordinary = 2d * middle;
        return Seq(middle, middle + 1).Choose(index => BedRail(arch, section, index == middle, ordinary, ordinary, low, high)
            .Map(rail => (index, rail, BedLine(arch, section, section.Beds[index])))).Strict();
    }

    public static (Ray3d Ray, double Pitch) RowGuide(Arch arch) {
        Vector3d along = arch.Span.Frame.XAxis;
        double pitch = arch.Length + arch.Pier;
        double foot = arch.Ring.Map(static ring => ring.Foot).IfNone(0d);
        return (new Ray3d(arch.Span.End + along * (foot - pitch), along), pitch);
    }

    public static Ray3d PierRay(Arch arch) => new(arch.Span.End, arch.Span.Frame.XAxis);

    private static readonly ConditionalWeakTable<Arch, Lazy<(Option<Rail> Bays, Option<Rail> Pier)>> s_rowTracks = [];

    public static (Option<Rail> Bays, Option<Rail> Pier) RowTracks(Arch arch)
        => s_rowTracks.GetValue(arch, static held => new(() => held.Row.Rail
            .Bind(rail => rail.Read(curve => CurvedTracks(held, curve)).ToOption()).IfNone(default((Option<Rail>, Option<Rail>))))).Value;

    private static Fin<(Option<Rail> Bays, Option<Rail> Pier)> CurvedTracks(Arch arch, Curve curve) {
        double length = curve.GetLength();
        int count = arch.Row.Bays;
        double Foot(Point3d point) => curve.ClosestPoint(point, out double parameter)
            ? parameter <= curve.Domain.T0 ? 0d : curve.GetLength(new Interval(curve.Domain.T0, parameter)) : 0d;
        double first = Foot(arch.Span.End);
        double second = arch.Stood.At(1).Map(bay => Foot(bay.Span.Start)).IfNone(first);
        double gap = count > 1 ? double.Max(second - first, 0d) : arch.Pier;
        double minimum = arch.Ring.Map(static ring => 2d * ring.Foot).IfNone(0d);
        double maxPier = count > 1 ? (length - count * Rhino.RhinoMath.ZeroTolerance) / (count - 1d) : 0d;
        int maxBays = gap > 0d ? int.Min(arch.RowCapacity, int.CreateSaturating(1d + length / gap)) : arch.RowCapacity;
        int divisions = int.Log2(arch.RowCapacity) + 2;
        Option<Rail> Track(double low, double current, double high, Func<double, double> station, Func<double, double> value, Func<double, double> location)
            => high > low && current >= low && current <= high
                ? Rail.Through(toSeq(Enumerable.Range(0, divisions + 1).Select(index => value(double.Lerp(station(low), station(high), index / (double)divisions)))
                .Append(low).Append(current).Append(high).Where(at => at >= low && at <= high).Distinct().Order().Select(at => {
                    double along = double.Clamp(location(at), 0d, length);
                    return (At: at, Point: along <= 0d ? curve.PointAtStart : along >= length ? curve.PointAtEnd : curve.PointAtLength(along));
                }).DistinctBy(static point => point.Point)).Strict()) : None;

        static double Inverse(double value) => 1d / value;
        return (Track(1d, count, int.Max(count, maxBays), Inverse, Inverse, at => first + (length + gap) * (1d / at - 1d / count)),
            count > 1 ? Track(minimum, arch.Pier, maxPier, identity, identity, at => second + (at - arch.Pier) / count) : None);
    }
}
