using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Mounting;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IInterpolated<TSelf> where TSelf : IInterpolated<TSelf> {
    public Option<TSelf> Toward(TSelf to, float progress);

    public float Distance(TSelf to);
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Morph<T>(T From, T To, NodaTime.Duration Start, TimingCurve Curve) where T : IInterpolated<T> {
    private const double Probe = 1d / 256d;

    public T At(NodaTime.Duration now) => Curve.At(now - Start).Bind(at => From.Toward(To, (float)at.Progress)).IfNone(To);

    public bool Settled(NodaTime.Duration now) => Curve.Settled(now - Start);

    public Morph<T> Retargeted(T to, NodaTime.Duration now, TimingCurve curve)
        => To.Equals(to) ? this : Curve.At(now - Start)
            .Bind(sample => From.Toward(To, (float)sample.Progress).Map(here => {
                double step = sample.Progress > 0.5d ? -Probe : Probe;
                float remaining = here.Distance(to);
                double velocity = From.Toward(To, (float)(sample.Progress + step))
                    .Map(ahead => sample.Rate * (remaining - ahead.Distance(to)) / (step * remaining))
                    .Filter(double.IsFinite).IfNone(0d);
                return new Morph<T>(here, to, now, curve.WithVelocity(velocity));
            })).IfNone(() => new Morph<T>(To, to, now, curve.WithVelocity(0d)));
}

internal readonly record struct Tween(SKRect Frame, Fraction Alpha) : IInterpolated<Tween> {
    private Vector4 Edges => new(Frame.Left, Frame.Top, Frame.Right, Frame.Bottom);

    public Option<Tween> Toward(Tween to, float progress) {
        Vector4 edges = Vector4.Lerp(Edges, to.Edges, progress);
        return Alpha.Toward(to.Alpha, progress).Map(alpha => new Tween(new SKRect(edges.X, edges.Y, edges.Z, edges.W), alpha));
    }

    public float Distance(Tween to) => float.Hypot(Vector4.Distance(Edges, to.Edges), Alpha.Distance(to.Alpha));

    internal SKPoint Shift(LayoutNode layout) => Frame.Location - layout.Frame.Location;

    internal SKRect Bounds() => SKRect.Create(Frame.Location, new SKSize(float.Max(0f, Frame.Width), float.Max(0f, Frame.Height)));

    internal static Tween Of(LayoutNode layout) => new(layout.Frame, layout.View.Style.Opacity);
}

internal readonly record struct Decomposition(Vector3 Scale, Quaternion Rotation, Vector3 Translation, float Shear = 0f) : IInterpolated<Decomposition> {
    internal static Decomposition Planar(Matrix4x4 matrix) {
        Vector2 first = new(matrix.M11, matrix.M12);
        Vector2 second = new(matrix.M21, matrix.M22);
        float length = float.Hypot(first.X, first.Y);
        Vector2 axis = length > 0f ? first / length : Vector2.UnitX;
        return new Decomposition(
            new Vector3(length, Vector2.Dot(second, new Vector2(-axis.Y, axis.X)), 1f),
            Quaternion.CreateFromAxisAngle(Vector3.UnitZ, float.Atan2(axis.Y, axis.X)),
            matrix.Translation, Vector2.Dot(second, axis));
    }

    internal Matrix4x4 Matrix => (Matrix4x4.CreateScale(Scale) with { M21 = Shear }) * Matrix4x4.CreateFromQuaternion(Rotation) * Matrix4x4.CreateTranslation(Translation);

    public Option<Decomposition> Toward(Decomposition to, float progress)
        => progress switch {
            float.NaN => None,
            _ => new Decomposition(Vector3.Lerp(Scale, to.Scale, progress),
                Quaternion.Slerp(Rotation, to.Rotation, progress),
                Vector3.Lerp(Translation, to.Translation, progress),
                float.Lerp(Shear, to.Shear, progress)),
        };

    public float Distance(Decomposition to)
        => float.Hypot(float.Hypot(float.Hypot(Vector3.Distance(Scale, to.Scale), Shear - to.Shear),
            Vector3.Distance(Translation, to.Translation)),
            2f * MathF.Acos(float.Clamp(MathF.Abs(Quaternion.Dot(Rotation, to.Rotation)), 0f, 1f)));
}

internal sealed record Exit(LayoutNode Last, NodePlace Place, Morph<Fraction> Opacity) {
    internal SKPoint At => Last.Frame.Location + Place.Origin;
}

internal readonly record struct LiveState(Seq<Key> Path, StyleState Tone);

internal sealed record Tweens {

    // --- [STATE]

    internal static Tweens Idle { get; } = new();

    internal HashMap<LiveState, Morph<Fraction>> Fades { get; init; }
    internal HashMap<Seq<Key>, Morph<Tween>> Transitions { get; init; }
    internal HashMap<Seq<Key>, Morph<Decomposition>> Transforms { get; init; }
    internal HashMap<Seq<Key>, Morph<PlotPlane>> Planes { get; init; }
    internal HashMap<Seq<Key>, Morph<Figure>> Figures { get; init; }
    internal HashMap<Key, Morph<Tween>> Panes { get; init; }
    internal HashMap<Seq<Key>, Exit> Leaving { get; init; }

    // --- [CHANNELS]

    private static readonly Func<LayoutNode, Option<Tween>> s_framed = static layout => Some(Tween.Of(layout));
    private static readonly Func<LayoutNode, Option<Decomposition>> s_turned = static layout =>
        layout.View.Style.Transform.Map(static Matrix4x4 (turn) => (SKMatrix44)turn).IfNone(Matrix4x4.Identity) switch {
        { M14: 0f, M24: 0f, M34: 0f, M44: 1f } affine when Matrix4x4.Decompose(affine,
            out Vector3 scale, out Quaternion rotation, out Vector3 translation) => new Decomposition(scale, rotation, translation),
        { M13: 0f, M14: 0f, M23: 0f, M24: 0f, M31: 0f, M32: 0f, M33: 1f, M34: 0f, M44: 1f } planar => Decomposition.Planar(planar),
            _ => None,
        };
    private static readonly Func<LayoutNode, Option<PlotPlane>> s_plotted = static layout => layout.View.Case<View.Plotted>().Map(static plotted => plotted.Plane);
    private static readonly Func<LayoutNode, Option<Figure>> s_traced = static layout => layout.View.Traced;

    // --- [DERIVED]

    internal bool Running => !Fades.IsEmpty || !Transitions.IsEmpty || !Transforms.IsEmpty || !Planes.IsEmpty || !Figures.IsEmpty || !Panes.IsEmpty || !Leaving.IsEmpty;

    internal static Timing Timed(LayoutNode layout) => layout.Cascade.Theme.Timing.At(layout.Style.Motion);

    internal Tween Pane(Key pane, Tween rest, NodaTime.Duration now) => Panes.Find(pane).Map(morph => morph.At(now)).IfNone(rest);

    internal HashMap<Seq<Key>, HashMap<StyleState, float>> Tones(Key pane, HashSet<LiveState> active, NodaTime.Duration now)
        => active.Union(Fades.Keys).ToSeq().Filter(key => key.Path.Head == Some(pane))
            .Map(key => (key, Weight: Fades.Find(key).Map(fade => (float)fade.At(now)).IfNone(1f)))
            .Filter(static entry => entry.Weight > 0f)
            .Fold(HashMap<Seq<Key>, HashMap<StyleState, float>>(),
                static (held, entry) => held.AddOrUpdate(entry.key.Path, tones => tones.AddOrUpdate(entry.key.Tone, entry.Weight),
                    () => HashMap((entry.key.Tone, entry.Weight))));

    internal HashMap<Seq<Key>, Tweened> Tweened(PaneTree tree, NodaTime.Duration now, bool presented)
        => toHashMap((Transitions.Keys.ToSeq() + Transforms.Keys.ToSeq() + Planes.Keys.ToSeq() + Figures.Keys.ToSeq()).Distinct()
            .Filter(path => path.Head == Some(tree.Pane))
            .Choose(path =>
            from layout in tree.Index.Find(path)
            let frame = Transitions.Find(path).Map(morph => morph.At(now))
            select (path, new Tweened {
                Shift = presented || layout.Style.Motion != MotionLevel.Full ? SKPoint.Empty : frame.Map(value => value.Shift(layout)).IfNone(SKPoint.Empty),
                Opacity = frame.Map(value => (float)value.Alpha * (ReferenceEquals(layout.Style, layout.Cascade.Enclosing) ? 1f : layout.Style.Opacity)),
                Transform = Transforms.Find(path).Map(morph => morph.At(now).Matrix),
                Plane = Planes.Find(path).Map(morph => morph.At(now)),
                Figure = Figures.Find(path).Map(morph => morph.At(now)),
            })));

    internal Option<PaneTree> Sampled(PaneTree tree, NodaTime.Duration now) {
        HashMap<Seq<Key>, SKRect> moving = toHashMap(toSeq(Transitions.AsIterable()).Choose(entry =>
            from layout in tree.Index.Find(entry.Key)
            let current = entry.Value.At(now).Bounds()
            where layout.Style.Motion == MotionLevel.Full && current != layout.Frame
            select (entry.Key, current)));
        return moving.IsEmpty ? None : Some(tree.Sampled(moving));
    }

    internal Seq<Departure> Departures(Key pane, NodaTime.Duration now)
        => toSeq(Leaving.AsIterable()).Filter(entry => entry.Key.Head == Some(pane))
            .Map(entry => new Departure(entry.Value.Last, entry.Value.Place, entry.Value.At, (float)entry.Value.Opacity.At(now)));

    internal SKPoint Shift(PaneTree tree, Seq<Key> path, NodaTime.Duration now)
        => Transitions.IsEmpty switch {
            true => SKPoint.Empty,
            false => path.Inits.Choose(above =>
                from transition in Transitions.Find(above)
                from layout in tree.Index.Find(above)
                where layout.Style.Motion == MotionLevel.Full
                select transition.At(now).Shift(layout)).Fold(SKPoint.Empty, static (sum, shift) => sum + shift),
        };

    private Damage Reach(PaneTree tree, NodaTime.Duration prior, NodaTime.Duration now)
        => new(Fades.Keys.ToSeq().Filter(key => key.Path.Head == Some(tree.Pane)).Choose(key => Bounds(tree, key).Map(static held => held.Damage))
            + (from path in (Transitions.Keys.ToSeq() + Planes.Keys.ToSeq() + Figures.Keys.ToSeq()).Filter(path => path.Head == Some(tree.Pane))
               from layout in tree.Index.Find(path).ToSeq()
               from place in tree.Places.Find(path).ToSeq()
               from time in Seq(prior, now).Distinct()
               let box = Transitions.Find(path).Filter(_ => layout.Style.Motion == MotionLevel.Full).Map(move => move.At(time).Bounds())
                   .Map(frame => SKRect.Union(layout.SubtreeBounds, SKRect.Inflate(SKRect.Create(layout.Frame.Location, frame.Size), layout.Style.Overhang, layout.Style.Overhang)))
                   .IfNone(layout.SubtreeBounds)
               select SKRect.Intersect(NodePlace.Absolute(box, place.Origin + Shift(tree, path, time)), place.Clip))
            + Transforms.Keys.ToSeq().Filter(path => path.Head == Some(tree.Pane)).Choose(path => tree.Places.Find(path).Map(static place => place.Clip))
            + toSeq(Leaving.AsIterable()).Filter(entry => entry.Key.Head == Some(tree.Pane))
                .Map(static entry => SKRect.Intersect(NodePlace.Absolute(entry.Value.Last.SubtreeBounds, entry.Value.Place.Origin), entry.Value.Place.Clip)));

    // --- [TRANSITIONS]

    internal Tweens Started(Option<PaneTree> prior, PaneTree next, NodaTime.Duration now)
        => prior.Filter(held => !ReferenceEquals(held, next)).Match(
            Some: held => this with {
                Transitions = Transitions.Filter((path, _) => path.Head != Some(next.Pane))
                    .AddOrUpdateRange(next.Transiting.Filter(static layout => layout.Style.Motion != MotionLevel.None && (layout.View.Key.IsSome || Chosen(layout)))
                    .Choose(layout => Transited(held, next, layout, now).Map(transition => (layout.Path, transition)))),
                Transforms = Morphs(held, next, Transforms, now, s_turned),
                Planes = Morphs(held, next, Planes, now, s_plotted, next.Index.Values.ToSeq().Filter(static layout =>
                    layout.Style.Transition.IsNone && layout.View is View.Plotted plot && Timed(layout).Move.Animates
                    && plot.Plane.Dimensions.Exists(static dimension => dimension.Axis is Axis.Aligned))),
                Figures = Morphs(held, next, Figures, now, s_traced),
                Leaving = Leaving.Filter((path, _) => path.Head != Some(next.Pane) || held.Index.ContainsKey(path) == next.Index.ContainsKey(path))
                    .AddOrUpdateRange(held.Transiting
                        .Filter(layout => layout.View.Key.IsSome && !next.Index.ContainsKey(layout.Path) && next.Index.Find(layout.Path.Init)
                            .Exists(static parent => parent.Style.Motion != MotionLevel.None))
                        .Choose(layout => held.Places.Find(layout.Path).Map(place => (layout.Path, new Exit(layout, place,
                            new Morph<Fraction>(Transitions.Find(layout.Path).Map(transition => transition.At(now).Alpha).IfNone(layout.View.Style.Opacity), Fraction.MinValue, now,
                                layout.Style.Transition.IfNone(Timed(layout).Fade)))))))
                    .Union(Departed(held, next, now), static (_, _, departed) => departed),
            },
            None: () => this);

    internal Tweens Restyled(PaneTree prior, PaneTree next, NodaTime.Duration now)
        => (ReferenceEquals(prior, next) || prior.Layout.Cascade.Theme.Equals(next.Layout.Cascade.Theme) || !Timed(next.Layout).Hue.Animates) switch {
            true => this,
            false => this with {
                Leaving = Leaving.AddOrUpdate(Seq(prior.Pane),
                    new Exit(prior.Layout, NodePlace.Root(prior.Layout, prior.Window), new Morph<Fraction>(Fraction.MaxValue, Fraction.MinValue, now, Timed(next.Layout).Hue))),
            },
        };

    internal Tweens Pruned(HashMap<Key, PaneTree> trees)
        => this with {
            Transitions = Kept(Transitions, trees, s_framed),
            Transforms = Kept(Transforms, trees, s_turned),
            Planes = Kept(Planes, trees, s_plotted),
            Figures = Kept(Figures, trees, s_traced),
            Panes = Panes.Filter((pane, _) => trees.ContainsKey(pane)),
        };

    internal Tweens Moved(Key pane, Tween from, Tween to, TimingCurve curve, NodaTime.Duration now)
        => !curve.Animates ? this with { Panes = Panes.Remove(pane) } : Panes.Find(pane).Match(
            Some: open => this with { Panes = Panes.AddOrUpdate(pane, open.Retargeted(to, now, curve)) },
            None: () => (from == to) switch {
                true => this,
                false => this with { Panes = Panes.AddOrUpdate(pane, new Morph<Tween>(from, to, now, curve)) },
            });

    internal Tweens Sized(Key pane) => this with { Transitions = Transitions.Filter((path, _) => path.Head != Some(pane)) };

    internal Tweens Flying(Key flight, Seq<Key> left, Tween from, Tween to, TimingCurve curve, NodaTime.Duration now) => Moved(flight, from, to, curve, now) with { Leaving = Leaving.Remove(left) };

    internal Tweens Closing(PaneTree tree, Tween to, TimingCurve curve, NodaTime.Duration now)
        => Moved(tree.Pane, Pane(tree.Pane, new Tween(tree.Window, Fraction.MaxValue), now), to, curve, now) with {
            Leaving = Leaving.AddOrUpdate(Seq(tree.Pane),
                new Exit(tree.Layout, NodePlace.Root(tree.Layout, tree.Window), new Morph<Fraction>(Fraction.MaxValue, Fraction.MinValue, now, curve))),
        };

    internal bool Closed(Key pane, NodaTime.Duration now) => Leaving.Find(Seq(pane)).ForAll(exit => exit.Opacity.Settled(now)) && Panes.Find(pane).ForAll(morph => morph.Settled(now));

    private Option<Morph<Tween>> Transited(PaneTree prior, PaneTree next, LayoutNode layout, NodaTime.Duration now) {
        bool full = layout.Style.Motion == MotionLevel.Full;
        TimingCurve curve = full
            ? layout.Style.Transition.IfNone(Timed(layout).Move)
            : Timed(layout).Fade;
        Tween target = Tween.Of(layout);
        Option<Morph<Tween>> Moved(Morph<Tween> open)
            => Some(full ? open.Retargeted(target, now, curve) : new Morph<Tween>(target with { Alpha = open.At(now).Alpha }, target, now, curve))
                .Filter(static moved => moved.Curve.Animates && moved.From != moved.To);
        Morph<Tween> Rested(Tween from) => new(from, from, now, new TimingCurve.Instant());
        return Transitions.Find(layout.Path).Match(
            Some: Moved,
            None: () => prior.Index.Find(layout.Path).Match(
                Some: was => ReferenceEquals(was, layout) ? None : Moved(Rested(Tween.Of(was))),
                None: () => (full ? Slid(prior, next, layout).Map(Rested).Bind(Moved) : None)
                    || (layout.Path.Count > 1 && prior.Index.ContainsKey(layout.Path.Init)) switch {
                        true => Moved(Rested(Tween.Of(layout) with { Alpha = Leaving.Find(layout.Path).Map(left => left.Opacity.At(now)).IfNone(Fraction.MinValue) })),
                        false => None,
                    }));
    }

    private static bool Chosen(LayoutNode layout) => layout.View.Style.Role == Some(StyleRole.ChosenFill);

    private static Option<Tween> Slid(PaneTree prior, PaneTree next, LayoutNode layout)
        => from owner in Some(layout).Filter(Chosen).Bind(held => next.Owner(held.Path))
           from was in prior.Transiting.Find(held => Chosen(held) && !next.Index.ContainsKey(held.Path) && prior.Owner(held.Path) == Some(owner))
           from left in prior.Places.Find(was.Path)
           from place in next.Places.Find(layout.Path)
           select new Tween(SKRect.Create(NodePlace.Absolute(was.Frame, left.Origin).Location - place.Origin, was.Frame.Size), was.View.Style.Opacity);

    private HashMap<Seq<Key>, Exit> Departed(PaneTree prior, PaneTree next, NodaTime.Duration now) {
        Option<LayoutNode> Restyled(LayoutNode layout)
            => prior.Index.Find(layout.Path).Filter(was => layout.View.Key.IsSome && !ReferenceEquals(was, layout) && was.Style.States != layout.Style.States);
        return toHashMap(next.Transiting.Choose(layout =>
            from entered in Some(layout).Filter(static held => held.Style.Motion != MotionLevel.None)
            from was in Restyled(entered)
            where !layout.Path.Inits.Init.Exists(above => next.Index.Find(above).Bind(Restyled).IsSome)
            from place in prior.Places.Find(layout.Path)
            select (layout.Path, new Exit(was, place, new Morph<Fraction>(
                Leaving.Find(layout.Path).Map(held => held.Opacity.At(now)).IfNone(Fraction.MaxValue), Fraction.MinValue, now,
                layout.Style.Transition.IfNone(Timed(layout).Fade))))));
    }

    private static HashMap<Seq<Key>, Morph<T>> Morphs<T>(PaneTree prior, PaneTree next, HashMap<Seq<Key>, Morph<T>> open, NodaTime.Duration now, Func<LayoutNode, Option<T>> value,
        Seq<LayoutNode> additional = default) where T : IInterpolated<T>
        => open.Filter((path, _) => path.Head != Some(next.Pane)).AddOrUpdateRange((next.Transiting + additional).Choose(layout =>
            from before in prior.Index.Find(layout.Path)
            where layout.Style.Motion == MotionLevel.Full
            let held = open.Find(layout.Path)
            where held.IsSome || !ReferenceEquals(before, layout)
            from to in value(layout)
            from was in value(before)
            let curve = layout.Style.Transition.IfNone(() => Timed(layout).Move)
            let morph = held.Map(opened => opened.Retargeted(to, now, curve)).IfNone(() => new Morph<T>(was, to, now, curve))
            where curve.Animates && !morph.From.Equals(morph.To) && morph.From.Toward(morph.To, 0f).IsSome
            select (layout.Path, morph)));

    private static HashMap<Seq<Key>, Morph<T>> Kept<T>(HashMap<Seq<Key>, Morph<T>> open, HashMap<Key, PaneTree> trees, Func<LayoutNode, Option<T>> value) where T : IInterpolated<T>
        => open.Filter((path, morph) => path.Head.Bind(trees.Find).Bind(tree => tree.Index.Find(path)).Bind(value) == Some(morph.To));

    // --- [FADE]

    internal (Tweens Tweens, Damage Damage) Fading(PaneTree prior, PaneTree tree, HashSet<LiveState> was, HashSet<LiveState> active, NodaTime.Duration now) {
        HashSet<LiveState> changed = was.SymmetricExcept(active).Filter(key => key.Path.Head == Some(tree.Pane));
        static Option<SKRect> Ringed(PaneTree held, LiveState key) => key.Tone == StyleState.Focused ? Bounds(held, key).Map(static ring => ring.Damage) : None;
        return ((changed.IsEmpty && Fades.IsEmpty) switch {
            true => this,
            false => this with {
                Fades = changed.ToSeq().Fold(Fades.Filter((key, _) => key.Path.Head != Some(tree.Pane)
                    || tree.Index.Find(key.Path).Exists(static layout => layout.Style.Motion != MotionLevel.None)),
                (fades, key) => Faded(tree, fades, key, active, now)),
            },
        },
            new Damage((changed.ToSeq().Choose(key => Bounds(tree, key).Map(static held => held.Damage))
                + (ReferenceEquals(prior, tree) ? [] : was.Union(active).Union(Fades.Filter(fade => !fade.Settled(now)).Keys).ToSeq()
                    .Filter(key => key.Path.Head == Some(tree.Pane))
                    .Map(key => Seq(Ringed(prior, key), Ringed(tree, key)).Distinct()).Filter(static rings => rings.Count > 1).Bind(static rings => rings.Somes()))).Strict()));
    }

    private static HashMap<LiveState, Morph<Fraction>> Faded(PaneTree tree, HashMap<LiveState, Morph<Fraction>> fades,
        LiveState key, HashSet<LiveState> active, NodaTime.Duration now) {
        TimingCurve curve = Bounds(tree, key).Map(static held => held.Curve).IfNone(() => new TimingCurve.Instant());
        Fraction target = active.Contains(key) ? Fraction.MaxValue : Fraction.MinValue;
        Morph<Fraction> fade = fades.Find(key).Map(open => open.Retargeted(target, now, curve)).IfNone(() => new Morph<Fraction>(target.Complement, target, now, curve));
        return fade.Settled(now) ? fades.Remove(key) : fades.AddOrUpdate(key, fade);
    }

    private static Option<(SKRect Damage, TimingCurve Curve)> Bounds(PaneTree tree, LiveState key)
        => key.Tone == StyleState.Focused
            ? tree.FocusRing(key.Path).Map(static ring => (SKRect.Intersect(SKRect.Inflate(ring.Frame, ring.Style.Overhang, ring.Style.Overhang), ring.Place.Clip),
                ring.Style.Transition.IfNone(() => Timed(ring.Layout).Tone)))
            : from layout in tree.Index.Find(key.Path)
              from bounds in tree.Bounds(key.Path)
              select (bounds, layout.Style.Transition.IfNone(() => Timed(layout).Tone));

    // --- [TICK]

    internal (Tweens Tweens, HashMap<Key, Damage> Damage) Tick(HashMap<Key, PaneTree> trees, HashSet<Key> closing, NodaTime.Duration prior, NodaTime.Duration now)
        => (this with {
            Fades = Fades.Filter(fade => !fade.Settled(now)),
            Transitions = Transitions.Filter(morph => !morph.Settled(now)),
            Transforms = Transforms.Filter(morph => !morph.Settled(now)),
            Planes = Planes.Filter(morph => !morph.Settled(now)),
            Figures = Figures.Filter(morph => !morph.Settled(now)),
            Panes = Panes.Filter((pane, morph) => !morph.Settled(now) || closing.Contains(pane)),
            Leaving = Leaving.Filter((path, left) => !left.Opacity.Settled(now) || (path.Count is 1 && path.Head.Exists(closing.Contains))),
        }, trees.Map(tree => Reach(tree, prior, now)));
}
