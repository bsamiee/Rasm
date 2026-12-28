using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Motion;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct Tween(SKRect Frame, Fraction Alpha) : IInterpolated<Tween> {
    internal static Tween Of(LayoutNode layout) => new(layout.Frame, layout.View.Style.Opacity);

    private Vector4 Edges => new(Frame.Left, Frame.Top, Frame.Right, Frame.Bottom);

    public Option<Tween> Toward(Tween to, float progress) {
        Vector4 edges = Edges;
        return Alpha.Toward(to.Alpha, progress).Map(alpha => {
            Vector4 frame = Vector4.Lerp(edges, to.Edges, progress);
            return new Tween(new SKRect(frame.X, frame.Y, frame.Z, frame.W), alpha);
        });
    }

    public float Distance(Tween to) => float.Hypot(Vector4.Distance(Edges, to.Edges), Alpha.Distance(to.Alpha));

    internal SKRect Bounds() => SKRect.Create(Frame.Location, new SKSize(float.Max(0f, Frame.Width), float.Max(0f, Frame.Height)));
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
            new Vector3(matrix.M41, matrix.M42, matrix.M43),
            Vector2.Dot(second, axis));
    }

    internal Matrix4x4 Matrix => (Matrix4x4.CreateScale(Scale) with { M21 = Shear }) * Matrix4x4.CreateFromQuaternion(Rotation) * Matrix4x4.CreateTranslation(Translation);

    public Option<Decomposition> Toward(Decomposition to, float progress)
        => float.IsFinite(progress)
            ? Some(new Decomposition(
                Vector3.Lerp(Scale, to.Scale, progress),
                Quaternion.Slerp(Rotation, to.Rotation, progress),
                Vector3.Lerp(Translation, to.Translation, progress),
                float.Lerp(Shear, to.Shear, progress)))
            : None;

    public float Distance(Decomposition to)
        => float.Hypot(float.Hypot(float.Hypot(Vector3.Distance(Scale, to.Scale), Shear - to.Shear),
            Vector3.Distance(Translation, to.Translation)),
            2f * MathF.Acos(float.Clamp(MathF.Abs(Quaternion.Dot(Rotation, to.Rotation)), 0f, 1f)));
}

internal readonly record struct TransformValue(Decomposition Affine, Vector3 Perspective, bool Projective) : IInterpolated<TransformValue> {
    private const float SingularFloor = 1e-6f;

    internal static Option<TransformValue> From(SKMatrix raw)
        => Some(raw).Filter(Usable).Map(Normalized).Filter(Usable).Map(Decomposed);

    internal Matrix4x4 Matrix {
        get {
            Matrix4x4 affine = Affine.Matrix;
            return Projective ? affine with { M14 = Perspective.X, M24 = Perspective.Y, M44 = Perspective.Z } : affine;
        }
    }

    internal SKMatrix SKMatrix => ((SKMatrix44)Matrix).Matrix;

    private static SKMatrix Normalized(SKMatrix raw) {
        float inv = 1f / raw.Persp2;
        return new SKMatrix(
            raw.ScaleX * inv, raw.SkewX * inv, raw.TransX * inv,
            raw.SkewY * inv, raw.ScaleY * inv, raw.TransY * inv,
            raw.Persp0 * inv, raw.Persp1 * inv, 1f);
    }

    private static TransformValue Decomposed(SKMatrix normalized) {
        Matrix4x4 matrix = (SKMatrix44)normalized;
        bool projective = normalized.Persp0 is not 0f || normalized.Persp1 is not 0f;
        Decomposition affine = !projective && Matrix4x4.Decompose(matrix, out Vector3 scale, out Quaternion rotation, out Vector3 translation)
            ? new Decomposition(scale, rotation, translation)
            : Decomposition.Planar(matrix);
        return new TransformValue(affine, new Vector3(normalized.Persp0, normalized.Persp1, 1f), projective);
    }

    public Option<TransformValue> Toward(TransformValue to, float progress) {
        bool projective = Projective || to.Projective;
        Vector3 perspective = Perspective;
        return projective && float.Sign(Matrix.GetDeterminant()) != float.Sign(to.Matrix.GetDeterminant()) ? None
            : from affine in Affine.Toward(to.Affine, progress)
              let next = new TransformValue(affine, projective ? Vector3.Lerp(perspective, to.Perspective, progress) : Vector3.UnitZ, projective)
              where Usable(next.SKMatrix)
              select next;
    }

    public float Distance(TransformValue to)
        => float.Hypot(Affine.Distance(to.Affine), Vector3.Distance(Perspective, to.Perspective));

    private static bool Usable(SKMatrix matrix)
        => float.Abs(matrix.Persp2) > SingularFloor && float.IsFinite(matrix.Persp2)
            && float.IsFinite(matrix.ScaleX) && float.IsFinite(matrix.SkewX) && float.IsFinite(matrix.TransX)
            && float.IsFinite(matrix.SkewY) && float.IsFinite(matrix.ScaleY) && float.IsFinite(matrix.TransY)
            && float.IsFinite(matrix.Persp0) && float.IsFinite(matrix.Persp1) && matrix.IsInvertible;
}

internal sealed record Exit(LayoutNode Last, NodePlace Place, Animation<Fraction> Opacity) {
    internal SKPoint At => Last.Frame.Location + Place.Origin;
}

internal readonly record struct LiveState(Seq<Key> Path, StyleState Tone);

internal sealed record Tweens {
    internal static Tweens Idle { get; } = new();

    internal HashMap<LiveState, Animation<Fraction>> Fades { get; init; }
    internal HashMap<Seq<Key>, Animation<Tween>> Transitions { get; init; }
    internal HashMap<Seq<Key>, Animation<TransformValue>> Transforms { get; init; }
    internal HashMap<Seq<Key>, Animation<PlotPlane>> Planes { get; init; }
    internal HashMap<Seq<Key>, Animation<Figure>> Figures { get; init; }
    internal HashMap<Key, Animation<Tween>> Panes { get; init; }
    internal HashMap<Seq<Key>, Exit> Leaving { get; init; }

    private static readonly Func<LayoutNode, Option<Tween>> s_framed = static layout => Some(Tween.Of(layout));
    private static readonly Func<LayoutNode, Option<TransformValue>> s_turned = static layout =>
        TransformValue.From(layout.View.Style.Transform.IfNone(SKMatrix.Identity));
    private static readonly Func<LayoutNode, Option<PlotPlane>> s_plotted = static layout => layout.View.Case<View.Plotted>().Map(static plotted => plotted.Plane);
    private static readonly Func<LayoutNode, Option<Figure>> s_traced = static layout => layout.View.Traced;

    // --- [SAMPLING]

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

    internal Seq<Seq<Key>> AnimatedPaths
        => (Transitions.Keys.ToSeq() + Transforms.Keys.ToSeq() + Planes.Keys.ToSeq() + Figures.Keys.ToSeq()).Distinct();

    internal PaneTree Sampled(PaneTree tree, NodaTime.Duration now)
        => tree.Sampled(AnimatedPaths.Filter(path => path.Head == Some(tree.Pane)), layout => Sample(layout, now));

    private (SKRect Frame, View View) Sample(LayoutNode layout, NodaTime.Duration now) {
        Option<Tween> tween = Transitions.Find(layout.Path).Map(morph => morph.At(now));
        bool full = layout.Style.Motion == MotionLevel.Full;
        View view = (full ? layout.View.Case<View.Plotted>().Bind(plot => Planes.Find(layout.Path).Map<View>(morph => plot with { Plane = morph.At(now) }))
            || layout.View.Case<View.Mark>().Bind(mark => Figures.Find(layout.Path).Map<View>(morph => mark with { Figure = morph.At(now) })) : None).IfNone(layout.View);
        ElementStyle style = view.Style with {
            Transform = full ? Transforms.Find(layout.Path).Map(morph => morph.At(now).SKMatrix) | view.Style.Transform : view.Style.Transform,
            Opacity = tween.Map(static value => value.Alpha).IfNone(view.Style.Opacity),
        };
        return (full ? tween.Map(static value => value.Bounds()).IfNone(layout.Frame) : layout.Frame, style == view.Style ? view : view with { Style = style });
    }

    internal Seq<Departure> Departures(Key pane, NodaTime.Duration now)
        => toSeq(Leaving.AsIterable()).Filter(entry => entry.Key.Head == Some(pane))
            .Map(entry => new Departure(entry.Value.Last, entry.Value.Place, entry.Value.At, (float)entry.Value.Opacity.At(now)));

    private Damage Reach(PaneTree target, PaneTree priorShown, PaneTree nextShown) {
        Seq<SKRect> fadeAreas = Fades.Keys.ToSeq().Filter(key => key.Path.Head == Some(target.Pane))
            .Bind(key => Seq(Bounds(priorShown, key), Bounds(nextShown, key)).Somes().Map(static held => held.Damage));
        Seq<SKRect> animatedAreas = AnimatedPaths.Filter(path => path.Head == Some(target.Pane)).Bind(path =>
            Seq(ExtentIn(priorShown, path), ExtentIn(nextShown, path), ExtentIn(target, path)).Somes());
        Seq<SKRect> leavingAreas = toSeq(Leaving.AsIterable()).Filter(entry => entry.Key.Head == Some(target.Pane))
            .Choose(static entry => Damage.Extents(entry.Value.Last, entry.Value.Place));
        return new Damage((fadeAreas + animatedAreas + leavingAreas).Strict());

        static Option<SKRect> ExtentIn(PaneTree tree, Seq<Key> path)
            => tree.Places.At(path).Bind(static placed => Damage.Extents(placed.Layout, placed.Place));
    }

    // --- [TRANSITIONS]

    internal Tweens Started(Option<PaneTree> prior, PaneTree next, NodaTime.Duration now)
        => prior.Filter(held => !ReferenceEquals(held, next)).Match(
            Some: held => this with {
                Transitions = Transitions.Filter((path, _) => path.Head != Some(next.Pane))
                    .AddOrUpdateRange(next.Transiting.Filter(static layout => layout.Style.Motion != MotionLevel.None && (layout.View.Key.IsSome || Chosen(layout)))
                    .Choose(layout => Transited(held, next, layout, now).Map(transition => (layout.Path, transition)))),
                Transforms = Animated(held, next, Transforms, now, s_turned),
                Planes = Animated(held, next, Planes, now, s_plotted, next.Index.Values.ToSeq().Filter(static layout =>
                    layout.Style.Transition.IsNone && layout.View is View.Plotted plot && Timed(layout).Move.Animates
                    && plot.Plane.Dimensions.Exists(static dimension => dimension.Axis is Axis.Aligned))),
                Figures = Animated(held, next, Figures, now, s_traced),
                Leaving = Leaving.Filter((path, _) => path.Head != Some(next.Pane) || held.Index.ContainsKey(path) == next.Index.ContainsKey(path))
                    .AddOrUpdateRange(held.Transiting
                        .Filter(layout => layout.View.Key.IsSome && !next.Index.ContainsKey(layout.Path) && next.Index.Find(layout.Path.Init)
                            .Exists(static parent => parent.Style.Motion != MotionLevel.None))
                        .Choose(layout => held.Places.Find(layout.Path).Map(place => (layout.Path, new Exit(layout, place,
                            new Animation<Fraction>(Transitions.Find(layout.Path).Map(transition => transition.At(now).Alpha).IfNone(layout.View.Style.Opacity), Fraction.MinValue, now,
                                layout.Style.Transition.IfNone(Timed(layout).Fade)))))))
                    .Union(Departed(held, next, now), static (_, _, departed) => departed),
            },
            None: () => this);

    internal Tweens Restyled(PaneTree prior, PaneTree next, NodaTime.Duration now)
        => (ReferenceEquals(prior, next) || prior.Layout.Cascade.Theme.Equals(next.Layout.Cascade.Theme) || !Timed(next.Layout).Hue.Animates) switch {
            true => this,
            false => this with {
                Leaving = Leaving.AddOrUpdate(Seq(prior.Pane),
                    new Exit(prior.Layout, NodePlace.Root(prior.Layout, prior.Window), new Animation<Fraction>(Fraction.MaxValue, Fraction.MinValue, now, Timed(next.Layout).Hue))),
            },
        };

    internal Tweens Pruned(HashMap<Key, PaneTree> trees)
        => this with {
            Fades = Fades.Filter((state, _) => state.Path.Head.Bind(trees.Find).Bind(tree => tree.Index.Find(state.Path))
                .Exists(static layout => layout.Style.Motion != MotionLevel.None)),
            Transitions = Kept(Transitions, trees, s_framed),
            Transforms = Kept(Transforms, trees, s_turned),
            Planes = Kept(Planes, trees, s_plotted),
            Figures = Kept(Figures, trees, s_traced),
            Panes = Panes.Filter((pane, _) => trees.Find(pane).Exists(static tree => tree.Layout.Style.Motion != MotionLevel.None)),
            Leaving = Leaving.Filter((path, _) => path.Head.Bind(trees.Find).Exists(static tree => tree.Layout.Style.Motion != MotionLevel.None)),
        };

    internal Tweens Culled(StageLayout stage)
        => this with {
            Fades = Fades.Filter((state, _) => stage.IsConservativelyVisible(state.Path)),
            Transitions = Transitions.Filter((path, _) => stage.IsConservativelyVisible(path)),
            Transforms = Transforms.Filter((path, _) => stage.IsConservativelyVisible(path)),
            Planes = Planes.Filter((path, _) => stage.IsConservativelyVisible(path)),
            Figures = Figures.Filter((path, _) => stage.IsConservativelyVisible(path)),
            Leaving = Leaving.Filter(stage.IsExitVisible),
        };

    internal Tweens Moved(Key pane, Tween from, Tween to, TimingCurve curve, NodaTime.Duration now)
        => !curve.Animates ? this with { Panes = Panes.Remove(pane) } : Panes.Find(pane).Match(
            Some: open => this with { Panes = Panes.AddOrUpdate(pane, open.Retargeted(to, now, curve)) },
            None: () => (from == to) switch {
                true => this,
                false => this with { Panes = Panes.AddOrUpdate(pane, new Animation<Tween>(from, to, now, curve)) },
            });

    internal Tweens Sized(Key pane) => this with { Transitions = Transitions.Filter((path, _) => path.Head != Some(pane)) };

    internal Tweens Flying(Key flight, Seq<Key> left, Tween from, Tween to, TimingCurve curve, NodaTime.Duration now) => Moved(flight, from, to, curve, now) with { Leaving = Leaving.Remove(left) };

    internal Tweens Closing(PaneTree tree, SKRect frame, Tween to, TimingCurve curve, NodaTime.Duration now) {
        Tween start = Pane(tree.Pane, new Tween(frame, Fraction.MaxValue), now);
        return Moved(tree.Pane, start, to, curve, now) with {
            Leaving = Leaving.AddOrUpdate(Seq(tree.Pane),
                new Exit(tree.Layout, NodePlace.Root(tree.Layout, tree.Window), new Animation<Fraction>(start.Alpha, Fraction.MinValue, now, curve))),
        };
    }

    internal bool Closed(Key pane, NodaTime.Duration now) => Leaving.Find(Seq(pane)).ForAll(exit => exit.Opacity.Settled(now)) && Panes.Find(pane).ForAll(morph => morph.Settled(now));

    private Option<Animation<Tween>> Transited(PaneTree prior, PaneTree next, LayoutNode layout, NodaTime.Duration now) {
        bool full = layout.Style.Motion == MotionLevel.Full;
        TimingCurve curve = full
            ? layout.Style.Transition.IfNone(Timed(layout).Move)
            : Timed(layout).Fade;
        Tween target = Tween.Of(layout);
        Option<Animation<Tween>> Moved(Animation<Tween> open)
            => Some(full ? open.Retargeted(target, now, curve) : new Animation<Tween>(target with { Alpha = open.At(now).Alpha }, target, now, curve))
                .Filter(static moved => moved.Curve.Animates && moved.From != moved.To);
        Animation<Tween> Rested(Tween from) => new(from, from, now, TimingCurve.Instant);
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
            select (layout.Path, new Exit(was, place, new Animation<Fraction>(
                Leaving.Find(layout.Path).Map(held => held.Opacity.At(now)).IfNone(Fraction.MaxValue), Fraction.MinValue, now,
                layout.Style.Transition.IfNone(Timed(layout).Fade))))));
    }

    private static HashMap<Seq<Key>, Animation<T>> Animated<T>(PaneTree prior, PaneTree next, HashMap<Seq<Key>, Animation<T>> open, NodaTime.Duration now, Func<LayoutNode, Option<T>> value,
        Seq<LayoutNode> additional = default) where T : IInterpolated<T>
        => open.Filter((path, _) => path.Head != Some(next.Pane)).AddOrUpdateRange((next.Transiting + additional).Choose(layout =>
            from before in prior.Index.Find(layout.Path)
            where layout.Style.Motion == MotionLevel.Full
            let held = open.Find(layout.Path)
            where held.IsSome || !ReferenceEquals(before, layout)
            from to in value(layout)
            from was in value(before)
            let curve = layout.Style.Transition.IfNone(() => Timed(layout).Move)
            let morph = held.Map(opened => opened.Retargeted(to, now, curve))
                .IfNone(() => new Animation<T>(was, to, now, curve))
            where curve.Animates && !morph.From.Equals(morph.To)
                && morph.From.Toward(morph.To, 0f).IsSome
                && morph.From.Toward(morph.To, 0.5f).IsSome
                && morph.From.Toward(morph.To, 1f).IsSome
            select (layout.Path, morph)));

    private static HashMap<Seq<Key>, Animation<T>> Kept<T>(HashMap<Seq<Key>, Animation<T>> open, HashMap<Key, PaneTree> trees, Func<LayoutNode, Option<T>> value) where T : IInterpolated<T>
        => open.Filter((path, morph) => path.Head.Bind(trees.Find).Bind(tree => tree.Index.Find(path))
            .Filter(static layout => layout.Style.Motion != MotionLevel.None)
            .Bind(value) == Some(morph.To));

    internal (Tweens Tweens, HashMap<Key, Damage> Damage) Tick(
        HashMap<Key, PaneTree> trees, HashMap<Key, PaneTree> priorSampled, HashMap<Key, PaneTree> nextSampled,
        HashSet<Key> closing, Tweens activeBeforeCull, NodaTime.Duration now)
        => (this with {
            Fades = Fades.Filter(fade => !fade.Settled(now)),
            Transitions = Transitions.Filter(morph => !morph.Settled(now)),
            Transforms = Transforms.Filter(morph => !morph.Settled(now)),
            Planes = Planes.Filter(morph => !morph.Settled(now)),
            Figures = Figures.Filter(morph => !morph.Settled(now)),
            Panes = Panes.Filter((pane, morph) => !morph.Settled(now) || closing.Contains(pane)),
            Leaving = Leaving.Filter((path, left) => !left.Opacity.Settled(now) || (path.Count is 1 && path.Head.Exists(closing.Contains))),
        }, trees.Map((pane, tree) => activeBeforeCull.Reach(tree, priorSampled.Find(pane).IfNone(tree), nextSampled.Find(pane).IfNone(tree))));

    // --- [FADES]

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

    private static HashMap<LiveState, Animation<Fraction>> Faded(PaneTree tree, HashMap<LiveState, Animation<Fraction>> fades,
        LiveState key, HashSet<LiveState> active, NodaTime.Duration now) {
        TimingCurve curve = Bounds(tree, key).Map(static held => held.Curve).IfNone(TimingCurve.Instant);
        Fraction target = active.Contains(key) ? Fraction.MaxValue : Fraction.MinValue;
        Animation<Fraction> fade = fades.Find(key).Map(open => open.Retargeted(target, now, curve))
            .IfNone(() => new Animation<Fraction>(target.Complement, target, now, curve));
        return fade.Settled(now) ? fades.Remove(key) : fades.AddOrUpdate(key, fade);
    }

    private static Option<(SKRect Damage, TimingCurve Curve)> Bounds(PaneTree tree, LiveState key)
        => key.Tone == StyleState.Focused
            ? tree.FocusRing(key.Path).Map(static ring => (
                ring.Place.Transform.MapRect(SKRect.Intersect(SKRect.Inflate(ring.Frame, ring.Style.Overhang, ring.Style.Overhang), ring.Place.Clip)),
                ring.Style.Transition.IfNone(() => Timed(ring.Layout).Tone)))
            : from layout in tree.Index.Find(key.Path)
              from bounds in tree.Bounds(key.Path)
              select (bounds, layout.Style.Transition.IfNone(() => Timed(layout).Tone));
}
