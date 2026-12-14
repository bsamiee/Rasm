using System.Numerics;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Motion;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IInterpolated<TSelf> where TSelf : IInterpolated<TSelf> {
    public Option<TSelf> Toward(TSelf to, float progress);
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Morph<T>(T From, T To, NodaTime.Duration Start, TimingCurve Curve) where T : IInterpolated<T> {
    internal T At(NodaTime.Duration now) => At(Curve.At(now - Start));

    internal bool Settled(NodaTime.Duration now) => Curve.Settled(now - Start);

    internal Morph<T> Retargeted(T to, NodaTime.Duration now, TimingCurve curve, Func<T, T, float> distance)
        => To.Equals(to) ? this : Curve.At(now - Start) switch {
            var sampled => At(sampled) switch {
                var at => new(at, to, now, curve.WithVelocity(distance(at, to) switch {
                    0f => 0d,
                    var remaining => sampled.Map(static held => held.Rate).IfNone(0d) * distance(From, To) / remaining,
                })),
            },
        };

    private T At(Option<(double Progress, double Rate)> sampled) => sampled.Bind(at => From.Toward(To, (float)at.Progress)).IfNone(To);
}

internal readonly record struct Tween(SKRect Frame, Fraction Alpha) : IInterpolated<Tween> {
    private Vector4 Edges => new(Frame.Left, Frame.Top, Frame.Right, Frame.Bottom);

    public Option<Tween> Toward(Tween to, float progress) {
        Vector4 edges = Vector4.Lerp(Edges, to.Edges, progress);
        return Alpha.Toward(to.Alpha, progress).Map(alpha => new Tween(new SKRect(edges.X, edges.Y, edges.Z, edges.W), alpha));
    }

    internal SKPoint Shift(LayoutNode layout) => Frame.Location - layout.Frame.Location;

    internal static Tween Of(LayoutNode layout) => new(layout.Frame, layout.View.Opacity);

    internal static float Distance(Tween from, Tween to) => float.Hypot(Vector4.Distance(from.Edges, to.Edges), (float)to.Alpha - (float)from.Alpha);
}

internal readonly record struct Decomposition(Vector3 Scale, Quaternion Rotation, Vector3 Translation) : IInterpolated<Decomposition> {
    internal Matrix4x4 Matrix => Matrix4x4.CreateScale(Scale) * Matrix4x4.CreateFromQuaternion(Rotation) * Matrix4x4.CreateTranslation(Translation);

    public Option<Decomposition> Toward(Decomposition to, float progress)
        => new Decomposition(Vector3.Lerp(Scale, to.Scale, progress), Quaternion.Slerp(Rotation, to.Rotation, progress), Vector3.Lerp(Translation, to.Translation, progress));
}

internal sealed record ExitTransition(LayoutNode Last, Place Place, Morph<Fraction> Opacity) {
    internal SKPoint At => Last.Frame.Location + Place.Origin;
}

internal readonly record struct InteractionState(Seq<Key> Path, Interaction Interaction);

internal sealed record Animations {

    // --- [STATE]

    internal static Animations Idle { get; } = new();

    internal HashMap<InteractionState, Morph<Fraction>> Fades { get; init; }
    internal HashMap<Seq<Key>, Morph<Tween>> Transitions { get; init; }
    internal HashMap<Seq<Key>, Morph<Decomposition>> Transforms { get; init; }
    internal HashMap<Seq<Key>, Morph<PlotPlane>> Planes { get; init; }
    internal HashMap<Seq<Key>, Morph<Figure>> Figures { get; init; }
    private HashMap<Seq<Key>, ExitTransition> Exiting { get; init; }
    private HashMap<Seq<Key>, ExitTransition> Departing { get; init; }

    // --- [CHANNELS]

    private static readonly Func<LayoutNode, Option<Tween>> s_framed = static layout => Some(Tween.Of(layout));
    private static readonly Func<LayoutNode, Option<Decomposition>> s_turned = static layout => layout.View.Transform.IfNone(Matrix4x4.Identity) switch {
        { M14: 0f, M24: 0f, M34: 0f, M44: 1f } affine when Matrix4x4.Decompose(affine, out Vector3 scale, out Quaternion rotation, out Vector3 translation) => new Decomposition(scale, rotation, translation),
        _ => None,
    };
    private static readonly Func<LayoutNode, Option<PlotPlane>> s_plotted = static layout => layout.View.Plotted;
    private static readonly Func<LayoutNode, Option<Figure>> s_traced = static layout => layout.View.Traced;
    private static readonly Func<Fraction, Fraction, float> s_signed = static (from, to) => (float)to - (float)from;

    // --- [DERIVED]

    internal Seq<Seq<Key>> Morphing => Transitions.Keys.ToSeq() + Transforms.Keys.ToSeq() + Planes.Keys.ToSeq() + Figures.Keys.ToSeq();

    internal Seq<ExitTransition> Leaving => toSeq(Exiting.Values) + toSeq(Departing.Values);

    internal HashMap<InteractionState, float> StateLayers(HashSet<InteractionState> active, NodaTime.Duration now)
        => toHashMap(active.Union(Fades.Keys).ToSeq().Map(key => (key, Weight: Fades.Find(key).Map(fade => (float)fade.At(now)).IfNone(1f))).Filter(static entry => entry.Weight > 0f));

    internal Seq<Hosted> Hosted(Scene scene, NodaTime.Duration now)
        => Transitions.IsEmpty ? scene.Hosted : scene.Hosted.Map(hosted => hosted with { Frame = Place.Absolute(hosted.Frame, Shift(scene, hosted.Path, now)) });

    private Seq<SKRect> Reach(Scene scene, NodaTime.Duration prior, NodaTime.Duration now)
        => Fades.Keys.ToSeq().Choose(key => Bounds(scene, key).Map(static held => held.Damage))
        + (from path in Transitions.Keys.ToSeq() + Planes.Keys.ToSeq() + Figures.Keys.ToSeq()
           from held in (from layout in scene.Index.Find(path)
                         from place in scene.Places.Find(path)
                         select (Bounds: Place.Absolute(layout.SubtreeBounds, place.Origin), place.Clip)).ToSeq()
           from shift in Seq(Shift(scene, path, prior), Shift(scene, path, now)).Distinct()
           select SKRect.Intersect(Place.Absolute(held.Bounds, shift), held.Clip))
        + Transforms.Keys.ToSeq().Choose(path => scene.Places.Find(path).Map(static place => place.Clip))
        + Leaving.Map(static left => SKRect.Intersect(Place.Absolute(left.Last.SubtreeBounds, left.Place.Origin), left.Place.Clip));

    private SKPoint Shift(Scene scene, Seq<Key> path, NodaTime.Duration now)
        => Transitions.IsEmpty ? SKPoint.Empty : path.Inits.Choose(above =>
            from transition in Transitions.Find(above)
            from layout in scene.Index.Find(above)
            select transition.At(now).Shift(layout)).Fold(SKPoint.Empty, static (sum, shift) => sum + shift);

    private static bool Reduced(Scene scene) => scene.Layout.Cascade.Theme.States.Contains(StyleState.ReduceMotion);

    // --- [TRANSITIONS]

    internal Animations Started(Scene prior, Scene next, NodaTime.Duration now)
        => this with {
            Transitions = toHashMap(next.Order.Filter(static layout => layout.View.Key.IsSome && layout.Style.Transition.Animates).Choose(layout => Transited(prior, next, layout, now).Map(transition => (layout.Path, transition)))),
            Transforms = Morphs(prior, next, Transforms, now, s_turned),
            Planes = Morphs(prior, next, Planes, now, s_plotted),
            Figures = Morphs(prior, next, Figures, now, s_traced),
            Exiting = Exiting.Filter((path, _) => !next.Index.ContainsKey(path)).AddOrUpdateRange(prior.Order
                .Filter(layout => layout.View.Key.IsSome && layout.Style.Transition.Animates && !next.Index.ContainsKey(layout.Path) && next.Index.ContainsKey(layout.Path.Init))
                .Choose(layout => prior.Places.Find(layout.Path).Map(place => (layout.Path, new ExitTransition(layout, place,
                    new Morph<Fraction>(Transitions.Find(layout.Path).Map(transition => transition.At(now).Alpha).IfNone(layout.View.Opacity), Fraction.MinValue, now, layout.Style.Transition)))))),
            Departing = Departed(prior, next, now),
        };

    internal Animations Restyled(Scene prior, Scene next, NodaTime.Duration now)
        => ReferenceEquals(prior, next) ? this : (Reduced(next) && !Reduced(prior) ? (this with {
            Transitions = Transitions.Map(static open => open with { From = open.From with { Frame = open.To.Frame } }).Filter(static open => open.From != open.To),
            Transforms = [],
            Planes = [],
            Figures = [],
        }) : this) with { Departing = Departed(prior, next, now) };

    internal Animations Pruned(Scene scene)
        => this with {
            Transitions = Kept(Transitions, scene, s_framed),
            Transforms = Kept(Transforms, scene, s_turned),
            Planes = Kept(Planes, scene, s_plotted),
            Figures = Kept(Figures, scene, s_traced),
            Departing = Departing.Filter((path, _) => scene.Index.ContainsKey(path)),
        };

    private Option<Morph<Tween>> Transited(Scene prior, Scene next, LayoutNode layout, NodaTime.Duration now) {
        Option<Morph<Tween>> Moved(Morph<Tween> open) {
            Tween target = Tween.Of(layout);
            Tween Aligned(Tween held) => Reduced(next) ? held with { Frame = target.Frame } : held;
            return Some((open with { From = Aligned(open.From), To = Aligned(open.To) }).Retargeted(target, now, layout.Style.Transition, Tween.Distance)).Filter(static moved => moved.From != moved.To);
        }

        Morph<Tween> Rested(Tween from) => new(from, from, now, new TimingCurve.Instant());
        return Transitions.Find(layout.Path).Match(
            Some: Moved,
            None: () => prior.Index.Find(layout.Path).Match(
                Some: was => ReferenceEquals(was, layout) ? None : Moved(Rested(Tween.Of(was))),
                None: () => layout.Path.Count > 1 && prior.Index.ContainsKey(layout.Path.Init)
                    ? Moved(Rested(Tween.Of(layout) with { Alpha = Exiting.Find(layout.Path).Map(left => left.Opacity.At(now)).IfNone(Fraction.MinValue) }))
                    : None));
    }

    private HashMap<Seq<Key>, ExitTransition> Departed(Scene prior, Scene next, NodaTime.Duration now) {
        Option<LayoutNode> Restyled(LayoutNode layout)
            => layout.View.Key.IsSome && layout.Style.Transition.Animates
                ? prior.Index.Find(layout.Path).Filter(was => !ReferenceEquals(was, layout) && was.Style.States != layout.Style.States)
                : None;
        return Departing.Filter((path, _) => next.Index.ContainsKey(path)).AddOrUpdateRange(next.Order.Choose(layout =>
            from was in Restyled(layout)
            where !layout.Path.Inits.Init.Exists(above => next.Index.Find(above).Bind(Restyled).IsSome)
            from place in prior.Places.Find(layout.Path)
            select (layout.Path, new ExitTransition(was, place, new Morph<Fraction>(Departing.Find(layout.Path).Map(held => held.Opacity.At(now)).IfNone(Fraction.MaxValue), Fraction.MinValue, now, layout.Style.Transition)))));
    }

    private static HashMap<Seq<Key>, Morph<T>> Morphs<T>(Scene prior, Scene next, HashMap<Seq<Key>, Morph<T>> open, NodaTime.Duration now, Func<LayoutNode, Option<T>> value) where T : IInterpolated<T>
        => Reduced(next) ? [] : toHashMap(next.Order.Filter(static layout => layout.Style.Transition.Animates).Choose(layout =>
            from before in prior.Index.Find(layout.Path)
            let held = open.Find(layout.Path)
            where held.IsSome || !ReferenceEquals(before, layout)
            from to in value(layout)
            from was in value(before)
            from morph in held.Filter(running => running.To.Equals(to))
                || Some(held.Map(running => running.At(now)).IfNone(was)).Filter(start => !start.Equals(to) && start.Toward(to, 0f).IsSome).Map(start => new Morph<T>(start, to, now, layout.Style.Transition))
            select (layout.Path, morph)));

    private static HashMap<Seq<Key>, Morph<T>> Kept<T>(HashMap<Seq<Key>, Morph<T>> open, Scene scene, Func<LayoutNode, Option<T>> value) where T : IInterpolated<T>
        => open.Filter((path, morph) => scene.Index.Find(path).Bind(value) == Some(morph.To));

    // --- [FADE]

    internal (Animations Animations, Seq<SKRect> Damage) Fading(Scene prior, Scene scene, HashSet<InteractionState> was, HashSet<InteractionState> active, NodaTime.Duration now) {
        HashSet<InteractionState> changed = was.SymmetricExcept(active);
        Option<SKRect> Ringed(Scene held, InteractionState key) => key.Interaction == Interaction.Focused ? Bounds(held, key).Map(static ring => ring.Damage) : None;
        return (changed.IsEmpty && Fades.IsEmpty ? this : this with { Fades = changed.ToSeq().Fold(Fades.Filter((key, _) => scene.Index.ContainsKey(key.Path)), (fades, key) => Faded(scene, fades, key, active, now)) },
            (changed.ToSeq().Choose(key => Bounds(scene, key).Map(static held => held.Damage))
                + (ReferenceEquals(prior, scene) ? [] : from key in was.Union(active).Union(Fades.Filter(fade => !fade.Settled(now)).Keys).ToSeq()
                                                        let rings = Seq(Ringed(prior, key), Ringed(scene, key))
                                                        where rings[0] != rings[1]
                                                        from ring in rings.Somes()
                                                        select ring)).Strict());
    }

    private static HashMap<InteractionState, Morph<Fraction>> Faded(Scene scene, HashMap<InteractionState, Morph<Fraction>> fades, InteractionState key, HashSet<InteractionState> active, NodaTime.Duration now) {
        TimingCurve curve = Bounds(scene, key).Map(static held => held.Transition).IfNone(new TimingCurve.Instant());
        Fraction target = active.Contains(key) ? Fraction.MaxValue : Fraction.MinValue;
        Morph<Fraction> fade = fades.Find(key).Map(open => open.Retargeted(target, now, curve, s_signed)).IfNone(new Morph<Fraction>(target.Complement, target, now, curve));
        return fade.Settled(now) ? fades.Remove(key) : fades.AddOrUpdate(key, fade);
    }

    private static Option<(SKRect Damage, TimingCurve Transition)> Bounds(Scene scene, InteractionState key)
        => key.Interaction == Interaction.Focused
            ? scene.FocusRing(key.Path).Map(static ring => (SKRect.Intersect(SKRect.Inflate(ring.Frame, ring.Style.Overhang, ring.Style.Overhang), ring.Place.Clip), ring.Style.Transition))
            : from layout in scene.Index.Find(key.Path)
              from bounds in scene.Bounds(key.Path)
              select (bounds, layout.Style.Transition);

    // --- [TICK]

    internal (Animations Animations, Seq<SKRect> Damage) Tick(Scene scene, NodaTime.Duration prior, NodaTime.Duration now)
        => (this with {
            Fades = Fades.Filter(fade => !fade.Settled(now)),
            Transitions = Transitions.Filter(morph => !morph.Settled(now)),
            Transforms = Transforms.Filter(morph => !morph.Settled(now)),
            Planes = Planes.Filter(morph => !morph.Settled(now)),
            Figures = Figures.Filter(morph => !morph.Settled(now)),
            Exiting = Exiting.Filter(left => !left.Opacity.Settled(now)),
            Departing = Departing.Filter(left => !left.Opacity.Settled(now)),
        }, Reach(scene, prior, now));
}
