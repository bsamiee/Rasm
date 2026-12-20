using System.Drawing;
using System.Globalization;
using System.Numerics;
using Darkroom.Looks;
using Rasm.Storage.Records;
using Rasm.Drafting;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Plotting;
using Rhino;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record CompareSide {
    internal sealed record Plain : CompareSide;
    internal sealed record Prior : CompareSide;
    internal sealed record Model(Guid Mode, Guid Viewport) : CompareSide;
    internal sealed record Channel(RenderChannel Source) : CompareSide;
}

internal closed record PictureKind {
    internal sealed record Graded(EffectChain Stack) : PictureKind;
    internal sealed record Plain : PictureKind;
    internal sealed record Stops(EffectChain Stack, Unicolour Above, float BurnStops = ScopeKind.BurnStops, float Step = ScopeKind.ContourInterval) : PictureKind;
    internal sealed record Keyed(EffectChain Stack, FrameKey Key, CompareSide Against) : PictureKind;
    internal sealed record Isolated(EffectChain Stack, Coverage Mask, bool DimOutside, Unicolour Outline, Option<IsolationHatch> Hatch = default) : PictureKind {
        public Option<Guid> Effect { get; init; }
    }
    internal sealed record Film(EffectChain Stack, Guid Effect, DifferenceGain Gain, bool LightTheme) : PictureKind;
    internal sealed record Channel(RenderChannel Source) : PictureKind;
    internal sealed record ModelCapture(CameraView Camera, Guid Mode) : PictureKind;
}

[SmartEnum]
internal sealed partial class PartBy {
    public static readonly PartBy Material = new();
    public static readonly PartBy Object = new();
    public static readonly PartBy Light = new();
    public static readonly PartBy Distance = new();
    public static readonly PartBy Hue = new();
    public static readonly PartBy Gradient = new();
}

[SmartEnum]
internal sealed partial class VaryBy {
    public static readonly VaryBy Place = new();
    public static readonly VaryBy Distance = new();
    public static readonly VaryBy Light = new();
    public static readonly VaryBy Patches = new();
    public static readonly VaryBy Frames = new();
    public static readonly VaryBy Unlike = new();
}

internal closed record PictureTool {
    internal sealed record Light : PictureTool;
    internal sealed record Strip(TestStrip Bands) : PictureTool;
    internal sealed record Compare(FrameKey By, CompareSide Against) : PictureTool {
        internal static bool IsVertical(FrameKey.Line line)
            => float.Abs(line.Across.To.Vector.Y - line.Across.From.Vector.Y) >= float.Abs(line.Across.To.Vector.X - line.Across.From.Vector.X);
    }
    internal sealed record Stops : PictureTool;
    internal sealed record Frame(FrameRatio Ratio) : PictureTool {
        public bool SafeFrames { get; init; }
    }
    internal sealed record Part(Guid Effect, PartBy By) : PictureTool;
    internal sealed record Vary(Guid Effect, Key Setting) : PictureTool;
    internal sealed record HuePick(Guid Effect, Key Setting) : PictureTool;
    internal sealed record Changes : PictureTool;
    internal sealed record Layers : PictureTool {
        public HashSet<Key> Hidden { get; init; }
        public Option<RenderChannel> Channel { get; init; }
    }
}

internal closed record PicturePreview {
    internal sealed record Chain(EffectChain Stack) : PicturePreview;
    internal sealed record Layer(Guid Id, LayerProof Mode) : PicturePreview;

    internal EffectChain Applied(EffectChain stack)
        => this switch {
            Chain chain => chain.Stack,
            Layer layer => stack.Find(layer.Id).Bind(effect => stack.Applied(new EffectEdit.Replace(effect with {
                On = layer.Mode is not LayerProof.Bypassed,
            })).ToOption()).IfNone(stack),
        };
}

internal enum LayerProof { Enabled, Bypassed, Difference }

internal closed record StripContent {
    internal sealed record Looks : StripContent;
    internal sealed record Strengths(StripSource.Strengths Source) : StripContent;
    internal sealed record Views : StripContent;
    internal sealed record Levels : StripContent;
    internal sealed record Night : StripContent;
}

internal closed record WallState(Option<WorkId> Seen) {
    internal sealed record Closed(Option<WorkId> Seen) : WallState(Seen);
    internal sealed record Every(Option<WorkId> Seen, Option<Guid> Target = default) : WallState(Seen);
    internal sealed record Morning(Option<WorkId> Seen) : WallState(Seen);
}

internal closed record StripSource {
    internal sealed record Looks : StripSource;
    internal sealed record Family(EffectFamily Kind) : StripSource;
    internal sealed record Strengths(Guid Effect, Key Setting) : StripSource;
}

internal sealed record TestBand(Key Id, string Label, bool Current, Fin<Option<EffectChain>> Grade, Func<DarkroomState, Fin<IO<Unit>>> Pick) {
    internal Option<EffectChain> Chain => Grade.ToOption().Flatten();
}

internal sealed record TestStrip(StripSource Source, int StepZoom = 0,
    Option<(Key Id, long Started)> Filling = default) {
    internal Guid Session { get; } = Guid.CreateVersion7();
    internal ComparisonPage Comparison => new(Session, Page);
    public int Page { get; init; }

    internal int PageCount(DarkroomState room) => Source is StripSource.Looks ? ComparisonPage.Count(room.Looks.Stacks.Count) : 1;

    internal int PageOf(DarkroomState room) => ComparisonPage.Clamped(Page, PageCount(room));

    internal TestStrip AtLook(DarkroomState room, Option<Guid> look)
        => this with {
            Page = look.Bind(id => room.Looks.Stacks.Map((saved, index) => (saved.Id, Index: index))
            .Find(item => item.Id == id).Map(static item => item.Index / ComparisonPage.Length)).IfNone(0)
        };

    public Fin<TestStrip> Zoom(Scale scale, int shift) {
        TestStrip next = this with { StepZoom = StepZoom + shift };
        return Step(scale) == next.Step(scale) ? Error.New(DarkroomWords.Write(LocalText.Culture,
            shift > 0 ? "Refusal.Strip.FullRange" : "Refusal.Strip.SmallestStep")) : next;
    }

    private static readonly Property<Effect, float> s_exposure = Effect.Setting(static (SceneExposure exposure) => exposure.Stops);

    public Seq<TestBand> Bands(DarkroomState room) {
        QuantityFormat format = RhinoQuantities.Of(room.Document);
        return Source switch {
            StripSource.Looks => LookBands(room, format.Culture),
            StripSource.Family family => new TestBand(new Key.Named(nameof(EffectChain)), DarkroomWords.Write(format.Culture, "Strip.AsItIs"), Current: true, Some(room.Stack), static _ => unitIO)
                .Cons(EffectRows.Available(room.Stack).Filter(kind => kind.Family == family.Kind).Map(kind =>
                    EffectRows.Tried(room.Stack, kind).ToOption().Map(trial =>
                        new TestBand(DarkroomInterface.KeyOf(kind.Id), kind.Name, Current: false, Some(trial.Stack), state => state.Apply(trial.Edit)))).Somes()),
            StripSource.Strengths strengths => room.Stack.Find(strengths.Effect)
                .Map(effect => effect.Read(new Strengths(this, strengths.Setting, room.Stack, format))).IfNone([]),
        };
    }

    private Seq<TestBand> LookBands(DarkroomState room, CultureInfo culture) {
        bool edited = room.LookChanged;
        Seq<TestBand> baseline = [
            new(new Key.Named(nameof(DarkroomView.ModelReference)), DarkroomWords.Write(culture, "Strip.Model"), room.ShowingModel, Option<EffectChain>.None, static state => DarkroomState.Write(state.Document,
                view => view with { ModelReference = Some(state.Picture.SourceId), Preview = None })),
            .. Conversions.Present(edited, new TestBand(new Key.Named(nameof(DarkroomState.Stack)), DarkroomWords.Write(culture, "Strip.Edits"), !room.ShowingModel,
                Some(room.Stack), static state => DarkroomState.Write(state.Document,
                    static view => view with { ModelReference = None, Preview = None }))).ToSeq(),
        ];
        return baseline + ComparisonPage.Of(room.Looks.Stacks, Page).Map(look => {
            string label = look.DisplayName(culture);
            bool current = !edited && room.BaseLook.Exists(held => held.Id == look.Id);
            Fin<EffectChain> grade = current ? room.Stack : room.Picture.Frame.Match(
                Some: frame => LookLibrary.ForFrame(look, room.Stack, frame),
                None: () => room.Looks.Resolve(Some(look.Id), room.Stack));
            return new TestBand(DarkroomInterface.KeyOf(look.Id), label, current && !room.ShowingModel, grade.Map(static stack => Some(stack)),
                state => grade.Map(_ => when(!current, LookLibrary.Apply(state.Document, look, DarkroomWords.AppliedLook(label, culture))).As()
                    >> DarkroomState.Write(state.Document, static view => view with { ModelReference = None, Preview = None })));
        });
    }

    private double Step(Scale scale) {
        (double low, double high) = scale.Usual.IfNone((scale.Low.At, scale.High.At));
        double range = high - low;
        double divisions = Source is StripSource.Strengths strengths && strengths.Setting == s_exposure.Key ? 16d : 9d;
        double initial = double.IsFinite(range) ? range / divisions : double.Max(scale.Step, 1d);
        return double.Min(double.Max(double.ScaleB(initial, StepZoom), double.Min(scale.Step, initial)), (scale.High.At - scale.Low.At) / 4d);
    }

    private sealed record Strengths(TestStrip Strip, Key Setting, EffectChain Stack, QuantityFormat Format) : EffectReader<Seq<TestBand>> {
        public override Seq<TestBand> Read<T>(Effect<T> effect)
            => effect.Kind.Strength.Filter(main => main.Key == Setting).Match(
                Some: main => main.Open(new Steps<Effect>(this, main, effect, static held => Some(held), static (_, held) => held)),
                None: () => Property.Derived<T>().Find(member => member.Key == Setting)
                    .Map(member => member.Open(new Steps<T>(this, member, effect,
                        static held => held is Effect<T> typed ? Some(typed.State) : None,
                        static (held, state) => held is Effect<T> typed ? typed with { State = state } : Fault.Of(DarkroomReason.Missing, held.Id)))).IfNone([]));
    }

    private sealed record Steps<TState>(Strengths Bands, Property<TState> Property, Effect Effect,
        Func<Effect, Option<TState>> Project, Func<Effect, TState, Fin<Effect>> Replace) : IShapeReader<Seq<TestBand>> where TState : notnull {
        public Seq<TestBand> Read<T>() where T : notnull
            => Property is Property<TState, T> member ? (from current in Project(Effect)
                                                         from range in member.Domain(current) is Domain<T>.Measured measured ? Some(measured.Scale) : None
                                                         let step = Bands.Strip.Step(range)
                                                         where double.IsFinite(step) && step > 0d
                                                         from center in member.Read(current).Bind(static value => Domain.Number(value))
                                                         select Around(range, center, step)).IfNone([]) : [];

        private Seq<TestBand> Around(Scale scale, double center, double step) {
            double low = double.Clamp(center - 2d * step, scale.Low.At, double.Max(scale.Low.At, scale.High.At - 4d * step));
            int nearest = int.CreateSaturating(double.Round((center - low) / step, MidpointRounding.ToEven));
            return toSeq(Range(0, 5)).Choose(index => {
                double sample = index == nearest ? center : low + index * step;
                Fin<EffectEdit.Replace> Edited(Effect held)
                    => from state in Project(held).ToFin(Fault.Of(DarkroomReason.Missing, held.Id))
                       from updated in Property.Changed(state, _ => sample).ToFin(Fault.Of(DarkroomReason.Missing, Property.Key)).Bind(identity)
                       from changed in Replace(held, updated)
                       select new EffectEdit.Replace(changed with { On = true });
                return from edit in Edited(Effect).ToOption()
                       from value in Project(edit.Effect)
                       from stack in Bands.Stack.Applied(edit).ToOption()
                       select new TestBand(new Key.Ordinal((uint)index), Property.Said(value, Bands.Format), Effect.On && index == nearest, Some(stack),
                           state => state.Stack.Find(Effect.Id).ToFin(Fault.Of(DarkroomReason.Missing, Effect.Id)).Bind(Edited).Map(state.Apply));
            });
        }
    }
}

internal closed record FrameRatio {
    internal sealed record Whole : FrameRatio;
    internal sealed record Crop : FrameRatio;
    internal sealed record Proportion(int Wide, int Tall) : FrameRatio;

    internal sealed record Paper(SheetSize Size, SheetOrientation Orientation, double Dpi = 300d) : FrameRatio {
        public bool Metric => Size.Convention == DraftingConvention.Iso;

        public UnitSystem PrintUnit => Metric ? UnitSystem.Centimeters : UnitSystem.Inches;

        public Size Pixels {
            get {
                (UnitsNet.Length width, UnitsNet.Length height) = Orientation.Extent(Size);
                return new Size(int.CreateChecked(double.Round(width.Inches.ToDouble() * Dpi, MidpointRounding.AwayFromZero)),
                    int.CreateChecked(double.Round(height.Inches.ToDouble() * Dpi, MidpointRounding.AwayFromZero)));
            }
        }

        public RenderSize.Fixed RenderSize => new(Pixels) { Print = Some((Dpi, PrintUnit)) };

        internal Option<Factor> SheetAspect {
            get {
                (UnitsNet.Length width, UnitsNet.Length height) = Orientation.Extent(Size);
                return Factor.Validated((float)(width.Meters.ToDouble() / height.Meters.ToDouble())).ToOption();
            }
        }
    }

    public static FrameRatio ThreeTwo { get; } = new Proportion(3, 2);
    public static FrameRatio SixteenNine { get; } = new Proportion(16, 9);
    public static FrameRatio TwoOne { get; } = new Proportion(2, 1);
    public static FrameRatio Square { get; } = new Proportion(1, 1);

    public static Seq<RenderSize.Fixed> Presets(double aspect)
        => Seq(2160, 4320, 5760).Map(width => new RenderSize.Fixed(Extent(width, aspect)));

    public static Size Extent(int width, double aspect)
        => new(width, int.Max(1, int.CreateSaturating(double.Round(width / aspect, MidpointRounding.AwayFromZero))));

    public static RegionInfo RegionOf(CultureInfo culture) => culture.IsNeutralCulture || culture.Equals(CultureInfo.InvariantCulture) ? RegionInfo.CurrentRegion : new(culture.Name);

    public static Seq<Paper> Regional(RegionInfo region, double dpi = 300d)
        => (region.IsMetric
            ? Seq(SheetSize.Standard.A1, SheetSize.Standard.A2, SheetSize.Standard.A3)
            : Seq(SheetSize.Standard.ArchD, SheetSize.Standard.ArchC, SheetSize.Standard.ArchB, SheetSize.Standard.AnsiC))
            .Map(size => new Paper(size, SheetOrientation.Landscape, dpi));

    public Option<Factor> Aspect
        => this switch {
            Whole or Crop => None,
            Proportion ratio => Factor.Validated((float)ratio.Wide / ratio.Tall).ToOption(),
            Paper paper => paper.SheetAspect,
        };

    public double AspectAt(Size view)
        => Aspect.Map(static factor => (double)(float)factor).IfNone(() => view is { Width: > 0, Height: > 0 } ? (double)view.Width / view.Height : 1d);

    public Option<UnitRect> Area(Size view)
        => Aspect.Filter(_ => view is { Width: > 0, Height: > 0 })
            .Map(wide => (float)wide * view.Height / view.Width)
            .Map(static across => across switch {
                > 1f => new Vector2(1f, 1f / across),
                _ => new Vector2(across, 1f),
            })
            .Map(static share => new UnitRect(UnitPoint.Clamped((Vector2.One - share) / 2f), UnitPoint.Clamped((Vector2.One + share) / 2f)));

    public UnitRect Resized(UnitRect prior, UnitRect moved, Size view)
        => prior.Low == moved.Low ? Resized(prior, prior.Low, moved.High, view) : Resized(prior, prior.High, moved.Low, view);

    public UnitRect Resized(UnitRect prior, UnitPoint fixedCorner, UnitPoint pointer, Size view) {
        Vector2 anchored = fixedCorner.Vector;
        Vector2 direction = new(fixedCorner.X == prior.Low.X ? 1f : -1f, fixedCorner.Y == prior.Low.Y ? 1f : -1f);
        Vector2 requested = (pointer.Vector - anchored) * direction;
        Vector2 extent = Area(view).Map(area => {
            Vector2 span = area.High.Vector - area.Low.Vector;
            return span * float.Min(requested.X / span.X, requested.Y / span.Y);
        }).IfNone(requested);
        Vector2 moved = anchored + extent * direction;
        return requested.X * view.Width >= 1f && requested.Y * view.Height >= 1f
            ? new UnitRect(UnitPoint.Clamped(Vector2.Min(anchored, moved)), UnitPoint.Clamped(Vector2.Max(anchored, moved)))
            : prior;
    }
}

[SmartEnum]
internal sealed partial class ScopeKind {
    private static readonly Fin<PixelExtent> s_plot = PixelExtent.Validated(256, 256);

    internal const int ContourInterval = 2;
    internal const float BurnStops = 3.4f;
    internal const float HighlightQuantile = 0.995f;

    public static AxisRange Stops { get; } = AxisRange.Validated(-8f, 6f).ThrowIfFail();

    internal const int BinsPerStop = 8;
    internal static AxisRange HistogramStops { get; } = AxisRange.Validated(Stops.Low, 16f).ThrowIfFail();

    public static readonly ScopeKind Histogram = new(static working => Scope.Histogram.Validated(int.CreateChecked(HistogramStops.Span * BinsPerStop),
        HistogramStops.Low, HistogramStops.High, working).Map(static Scope (scope) => scope));
    public static readonly ScopeKind Waveform = new(static working => s_plot.Map(plot => (Scope)new Scope.Waveform(plot, working)));
    public static readonly ScopeKind Vectorscope = new(static _ => s_plot.Bind(static plot => Scope.Vectorscope.Validated(plot,
        YbrConfiguration.Rec709, magnification: 1f)).Map(static Scope (scope) => scope));
    public static readonly ScopeKind Chromaticity = new(static working => s_plot.Map(plot =>
        (Scope)new Scope.Chromaticity(plot, new ColorEncoding(working, new Transfer.Linear()))));

    [UseDelegateFromConstructor]
    public partial Fin<Scope> Scoped(Gamut working);
}
