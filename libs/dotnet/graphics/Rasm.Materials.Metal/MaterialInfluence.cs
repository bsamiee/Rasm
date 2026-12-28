using System.ComponentModel;
using System.Drawing;
using Rasm.Editing.Values;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using Rasm.Metal.Textures;
using Wacton.Unicolour;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Least differences that count as visible. Each one left out is the usual one, which a person just sees")]
public sealed record VisibleStep {
    [Description("Distance in Oklab, of the body or of any layer by its share")]
    public Option<double> Color { get; init; }

    [Description("Change of a perceptual roughness or of its direction")]
    public Option<double> Gloss { get; init; }

    [Description("Turn of the outermost surface")]
    public Option<UnitsNet.Angle> Slope { get; init; }

    [Description("Change of the share that matter covers, or of a layer's depth as a share of it")]
    public Option<double> Coverage { get; init; }

    internal material_threshold Parameters(double times) => new() {
        color = (float)Color.IfNone(0d),
        gloss = (float)Gloss.IfNone(0d),
        slope = (float)Slope.Map(static angle => double.Tan(angle.Radians)).IfNone(0d),
        share = (float)Coverage.IfNone(0d),
        gain = (float)times,
    };
}

[Description("Where a surface changes. The texture has one channel, the size of the change in steps a person just sees, so 1 and above is visible")]
public sealed record MaterialInfluence(TextureLease Steps, MapPlacement Placement,
    [property: Description("Greatest change, in the same steps")] double Greatest,
    [property: Description("Share of the surface that changes visibly")] double Share,
    [property: Description("Texels that hold every visible change. None where nothing changes, as with the grain of a sand whose share is 0")] Option<Rectangle> Bounds) : IDisposable {
    private const double Part = 1d / 20d;

    public bool IsEmpty => Bounds.IsNone;

    public void Dispose() => Steps.Dispose();

    internal Option<MaterialInfluence> Retain() => Steps.Retain().Map(steps => this with { Steps = steps });

    // --- [FINDING]

    [Description("Where another design changes the surface a raster forms. The raster stays as it is. Times multiplies each change, for a control that was moved by a part of its range")]
    public static IO<MaterialInfluence> Between(MaterialRaster raster, MaterialDesign other, VisibleStep? least = null, double times = 1d)
        => raster.Compared(other, (least ?? new()).Parameters(times)).Map(held => new MaterialInfluence(held.Steps, raster.Placement,
            held.Found.greatest, held.Found.covered > 0u ? (double)held.Found.marked / held.Found.covered : 0d,
            held.Found.marked > 0u ? Some(Rectangle.FromLTRB((int)held.Found.low.x, (int)held.Found.low.y, (int)held.Found.high.x, (int)held.Found.high.y)) : None));

    [Description("Where a control acts, found by moving it a part of its usual range. The place is that of the control, as wall.kiln.heat")]
    public static IO<MaterialInfluence> Of(MaterialRaster raster, string place, VisibleStep? least = null, double part = Part)
        => from moved in IO.lift(() => Moved(raster.Design, place, part))
           from influence in Between(raster, moved.Design, least, moved.Times)
           select influence;

    // --- [MOVING]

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
                   : Whole(new MaterialControl<Seq<double>>(step.Key, path, identity, static lanes => Some(lanes), counts: parameter is MaterialParameter.Entry or MaterialParameter.Surface), parameter)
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
}

[Description("""
    Says where controls act while a pointer moves over them. It waits until the pointer rests, the newest control wins, and each answer is kept until the design changes.
    A raster of its own, about 512 texels wide, answers soon and leaves the one on screen free
    """)]
public sealed class InfluenceProbe(MaterialRaster raster, VisibleStep? least = null) : IDisposable {
    private static readonly NodaTime.Duration s_rest = NodaTime.Duration.FromMilliseconds(200);

    private readonly Atom<HashMap<string, MaterialInfluence>> _kept = Atom(HashMap<string, MaterialInfluence>());
    private CancellationTokenSource _visit = new();

    [Description("None where another control was asked for before this one was answered. An answer that is kept comes at once. The caller disposes it")]
    public IO<Option<MaterialInfluence>> Rest(MaterialDesign design, string place, NodaTime.Duration? after = null)
        => from caller in IO.env
           from visit in IO.lift(Begun)
           from answer in IO.liftVAsync(async () => {
               using CancellationTokenSource either = CancellationTokenSource.CreateLinkedTokenSource(caller.Token, visit);
               using EnvIO scope = EnvIO.New(token: either.Token, syncContext: caller.SyncContext);
               return Some(await Found(design, place, after ?? s_rest).RunAsync(scope).ConfigureAwait(false));
           }).Catch(_ => visit.IsCancellationRequested && !caller.Token.IsCancellationRequested, static _ => IO.pure(Option<MaterialInfluence>.None))
           select answer;

    [Description("Ends the running search, as when the pointer leaves the controls")]
    public void Leave() => ignore(Begun());

    public void Dispose() {
        _visit.Cancel();
        _visit.Dispose();
        _ = Emptied();
    }

    private CancellationToken Begun() {
        CancellationTokenSource next = new();
        CancellationToken token = next.Token;
        Interlocked.Exchange(ref _visit, next).Cancel();
        return token;
    }

    private Unit Emptied() {
        HashMap<string, MaterialInfluence> held = _kept.Value;
        _ = _kept.Swap(static _ => HashMap<string, MaterialInfluence>());
        return held.Values.AsIterable().Iter(static influence => influence.Dispose());
    }

    private IO<MaterialInfluence> Found(MaterialDesign design, string place, NodaTime.Duration after)
        => IO.lift(() => raster.Design == design ? _kept.Value.Find(place).Bind(static held => held.Retain()) : None).Bind(kept => kept.Match(
            Some: IO.pure,
            None: () => from rested in IO.yieldFor(after.ToTimeSpan())
                        from edited in raster.Design == design ? unitIO : raster.Edit(design).Bind(_ => IO.lift(Emptied))
                        from influence in Searched(place)
                        select influence));

    private IO<MaterialInfluence> Searched(string place)
        => (from influence in use(MaterialInfluence.Of(raster, place, least))
            from kept in IO.lift(() => influence.Retain().Iter(held => ignore(_kept.Swap(rows => rows.AddOrUpdate(place, held)))))
            select influence).BracketFail();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ParameterMoves {
    extension(MaterialParameter.Valued parameter) {
        [Description("""
            The values a part of the usual range away, every one of them to the side with more room, and the times such a move goes into the range.
            A count, a choice and a draw take the next value. None where the control has no other
            """)]
        internal Option<(Seq<Seq<double>> Values, double Times)> Moved(Seq<Seq<double>> held, double part) {
            Option<(Seq<Seq<double>> Values, double Times)> moved = parameter switch {
                MaterialParameter.Word => None,
                MaterialParameter.Choice { Cases: var cases, Flags: var flags } => Some((Each(value => Next(cases, flags, (long)value)), 1d)),
                MaterialParameter.Entry or MaterialParameter.Surface or MaterialParameter.Number { Seed: true } => Some((Each(static value => value > 0d ? value - 1d : value + 1d), 1d)),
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
