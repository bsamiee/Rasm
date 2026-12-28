using System.ComponentModel;
using Rasm.Editing.Values;
using Rasm.Imaging.Shading;
using Wacton.Unicolour;

namespace Rasm.Materials.Designs;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("Moves a control a part of its usual range, to see where it acts")]
internal static class ControlMoves {
    // --- [DESIGNS]

    internal static Fin<(MaterialDesign Design, double Times)> Moved(MaterialDesign design, string place, double part)
        => from held in design.Located(place).ToFin(Fault.Of(MaterialReason.Absent, new MaterialRefusal(place)))
           from moved in Moved(design, held.Step, held.Path, part).ToFin(Fault.Of(MaterialReason.Unfit, new MaterialRefusal(place)))
           from varied in design.Edit(moved.Edit)
           select (varied, moved.Times);

    private static Option<(MaterialEdit Edit, double Times)> Moved(MaterialDesign design, MaterialStep step, string path, double part) {
        return from numbers in step.Numbers(path)
               from parameter in numbers.Place.Parameter is MaterialParameter.Valued valued ? Some(valued) : None
               from moved in numbers.Divided
                   ? Joined(numbers.Lanes.Map((_, lane) => Moved(design, step, $"{path}[{lane}]", part)).Somes().Strict())
                   : Whole(new MaterialControl<Seq<double>>(step.Key, path, identity, static lanes => Some(lanes), counts: parameter is MaterialParameter.Entry or MaterialParameter.Surface or MaterialParameter.Field), parameter)
               select moved;

        static Option<(MaterialEdit Edit, double Times)> Joined(Seq<(MaterialEdit Edit, double Times)> lanes)
            => lanes.IsEmpty ? None : Some((lanes.Fold(MaterialEdit.Empty, static (held, lane) => held + lane.Edit), lanes.Map(static lane => lane.Times).Max(1d)));

        Option<(MaterialEdit Edit, double Times)> Whole(MaterialControl<Seq<double>> control, MaterialParameter.Valued parameter)
            => from held in control.In(design)
               let curve = held.Following.Map(following => following.Response.Knots.IsEmpty ? following with { Response = Through(parameter, held.Value.Count) } : following)
               from moved in parameter.Moved(curve.Map(static following => following.Response.Knots.Map(static knot => knot.Value).Strict()).IfNone([held.Value]), part)
               select (control.Set(curve.Match(
                   Some: following => held with {
                       Followed = (following with {
                           Response = following.Response with { Knots = following.Response.Knots.Zip(moved.Values, static (knot, value) => knot with { Value = value }).Strict() },
                       }).Cons(held.Followed.Tail).Strict(),
                   },
                   None: () => held with { Value = moved.Values[0] })), moved.Times);
    }

    [Description("The line that gives what the field holds, for a control that takes it as it is")]
    private static Response<Seq<double>> Through(MaterialParameter.Valued parameter, int lanes)
        => new(Seq((parameter.UsualLeast || parameter.Least).IfNone(0d), (parameter.UsualMost || parameter.Most).IfNone(1d))
            .Map(end => new Knot<Seq<double>>(end, toSeq(Enumerable.Repeat(end, lanes)).Strict())).Strict()) { Blend = ResponseBlend.Linear };

    // --- [VALUES]

    extension(MaterialParameter.Valued parameter) {
        [Description("""
            The values a part of the usual range away, every one of them to the side with more room, and the times such a move goes into the range.
            A count, a choice and a draw take the next value. None where the control has no other
            """)]
        internal Option<(Seq<Seq<double>> Values, double Times)> Moved(Seq<Seq<double>> held, double part) {
            Option<(Seq<Seq<double>> Values, double Times)> moved = parameter switch {
                MaterialParameter.Word => None,
                MaterialParameter.Choice { Cases: var cases, Flags: var flags } => Some((Each(value => Next(cases, flags, (long)value)), 1d)),
                MaterialParameter.Entry or MaterialParameter.Surface or MaterialParameter.Field or MaterialParameter.Number { Seed: true } => Some((Each(static value => value > 0d ? value - 1d : value + 1d), 1d)),
                MaterialParameter.Color color when held.ForAll(static lanes => lanes.Count >= 3) => Some((Lit(color), 1d / part)),
                MaterialParameter.Color or MaterialParameter.Number => Some((Shifted(), parameter.Whole ? 1d : 1d / part)),
            };
            return moved.Filter(found => found.Values != held);

            Seq<Seq<double>> Each(Func<double, double> next) => held.Map(lanes => lanes.Map(next).Strict()).Strict();

            double Within(double value) => double.Clamp(value, parameter.Least.IfNone(double.NegativeInfinity), parameter.Most.IfNone(double.PositiveInfinity));

            Seq<Seq<double>> Shifted() {
                (double low, double high) = ((parameter.UsualLeast || parameter.Least).IfNone(double.NegativeInfinity), (parameter.UsualMost || parameter.Most).IfNone(double.PositiveInfinity));
                Seq<double> steps = held[0].Map((_, lane) => {
                    double mean = held.Average(lanes => lanes[lane]);
                    double range = double.IsFinite(high - low) ? high - low : double.Max(1d, double.Abs(mean));
                    return (parameter.Whole ? 1d : part * range) * (mean > (low + high) / 2d ? -1d : 1d);
                }).Strict();
                return held.Map(lanes => lanes.Zip(steps, (value, step) => Within(value + step)).Strict()).Strict();
            }

            Seq<Seq<double>> Lit(MaterialParameter.Color color) {
                Seq<Unicolour> tones = held.Map(static lanes => MaterialParameter.Color.From(toArray(lanes))).Strict();
                double step = tones.Average(static tone => tone.Oklab.L) > 0.5d ? -part : part;
                return tones.Map(tone => toSeq(color.To(new Unicolour(tone.Configuration, ColourSpace.Oklab, tone.Oklab.L + step, tone.Oklab.A, tone.Oklab.B, tone.Alpha.A)))
                    .Map(Within).Strict()).Strict();
            }
        }

        private bool Whole => parameter.Scalar is not parameter_scalar.float32;
    }

    private static double Next(Seq<MaterialCase> cases, bool several, long value) {
        long first = cases.Head.Map(static held => held.Value).IfNone(value);
        return several
            ? cases.Find(held => (value & held.Value) != held.Value).Map(held => value | held.Value).IfNone(value & ~first)
            : cases.Find(held => held.Value > value).Map(static held => held.Value).IfNone(first);
    }
}
