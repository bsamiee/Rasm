using System.Drawing;
using System.Numerics;
using System.Text.Json;
using Darkroom.Looks;
using Darkroom.Queue;
using Rasm.Data.Files;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rasm.UI;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.Display;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record PictureKind {
    internal sealed record Graded : PictureKind;
    internal sealed record Plain : PictureKind;
    internal sealed record Stops(float Low, float High) : PictureKind;
    internal sealed record Channel(RenderChannel Source) : PictureKind;
}

internal closed record PictureTool {
    internal sealed record Light(UnitPoint At) : PictureTool {
        public Option<PickKind> Picking { get; init; }
    }

    internal sealed record Strip(TestStrip Bands) : PictureTool;

    internal sealed record Compare(UnitLine Line, CompareSide Against) : PictureTool;

    internal sealed record Stops(float Low = -16f, float High = 8f) : PictureTool {
        public bool Levels { get; init; } = true;
    }

    internal sealed record Frame(FrameRatio Ratio) : PictureTool {
        public bool SafeFrames { get; init; } = true;
    }
}

internal closed record CompareSide {
    internal sealed record Plain : CompareSide;
    internal sealed record Model(Guid Mode) : CompareSide;
    internal sealed record Channel(RenderChannel Source) : CompareSide;
}

internal closed record TestStrip {
    internal sealed record Values(Guid Effect) : TestStrip;
    internal sealed record Looks : TestStrip;
    internal sealed record Family(EffectFamily Of) : TestStrip;
}

[SmartEnum]
internal sealed partial class FrameRatio {
    private static readonly UnitRect s_whole = new(UnitPoint.Start, new UnitPoint(Fraction.MaxValue, Fraction.MaxValue));

    public static readonly FrameRatio Whole = new(None);
    public static readonly FrameRatio ThreeTwo = new(Factor.Validated(3f / 2f).ToOption());
    public static readonly FrameRatio SixteenNine = new(Factor.Validated(16f / 9f).ToOption());
    public static readonly FrameRatio TwoOne = new(Factor.Validated(2f).ToOption());
    public static readonly FrameRatio Square = new(Some(Factor.Unit));

    public Option<Factor> Aspect { get; }

    public UnitRect Area(Size view)
        => Aspect.Filter(_ => view is { Width: > 0, Height: > 0 })
            .Map(wide => (float)wide * view.Height / view.Width)
            .Map(static across => across switch {
                > 1f => new Vector2(1f, 1f / across),
                _ => new Vector2(across, 1f),
            })
            .Map(static share => new UnitRect(
                new UnitPoint(Fraction.Clamped((1f - share.X) / 2f), Fraction.Clamped((1f - share.Y) / 2f)),
                new UnitPoint(Fraction.Clamped((1f + share.X) / 2f), Fraction.Clamped((1f + share.Y) / 2f))))
            .IfNone(s_whole);
}

[SmartEnum]
internal sealed partial class ScopeKind {
    private static readonly Fin<PixelExtent> s_plot = PixelExtent.Validated(256, 256);

    public static readonly ScopeKind Histogram = new(static working => Scope.Histogram.Validated(binsPerStop: 8, topStop: 8, working).Map(static scope => (Scope)scope));
    public static readonly ScopeKind Waveform = new(static working => s_plot.Map(plot => (Scope)new Scope.Waveform(plot, working)));
    public static readonly ScopeKind Vectorscope = new(static _ => s_plot.Bind(static plot => Scope.Vectorscope.Validated(plot, YbrConfiguration.Rec709, magnification: 1f)).Map(static scope => (Scope)scope));
    public static readonly ScopeKind Chromaticity = new(static working => s_plot.Map(plot => (Scope)new Scope.Chromaticity(plot, new ColorEncoding(working, new Transfer.Linear()))));

    [UseDelegateFromConstructor]
    public partial Fin<Scope> Scoped(Gamut working);
}

internal sealed record DarkroomView {
    public bool Picture { get; init; } = true;
    public bool Plain { get; init; }
    public bool Loupe { get; init; }
    public Option<PictureTool> Tool { get; init; }
    public Option<UnitRect> Region { get; init; }
    public bool Browser { get; init; }
    public bool Checks { get; init; }
    public bool Wall { get; init; }
    public HashSet<Guid> Marked { get; init; }
    public ScopeKind Scope { get; init; } = ScopeKind.Histogram;
    public Option<Guid> Effect { get; init; }
    public Option<Guid> Entry { get; init; }
}

internal sealed record DarkroomState(RhinoDoc Document, EffectChain Stack, LookLibrary Looks, RenderQueue Queue, RunReading Run, PictureReading Picture, DarkroomView View) {

    // --- [READINGS]

    public Option<Effect> Effect => View.Effect.Bind(Stack.Find);

    public Option<QueuedRender> Chosen => View.Entry.Bind(id => Queue.Entries.Find(entry => entry.Id == id));

    public QueuedRender Now
        => View.Region.Fold(Chosen.IfNone(static () => QueuedRender.Of(new RenderView.Active())), static (entry, area) => entry with { Region = new RenderRegion.Share(area) });

    public PictureKind Shown
        => View.Plain switch {
            true => new PictureKind.Plain(),
            false => View.Tool.Bind(static tool => tool switch {
                PictureTool.Stops stops => Some<PictureKind>(new PictureKind.Stops(stops.Low, stops.High)),
                PictureTool.Light or PictureTool.Strip or PictureTool.Compare or PictureTool.Frame => None,
            }).IfNone(static () => new PictureKind.Graded()),
        };

    public Option<SunWindow> Sun {
        get => Chosen.Bind(static entry => entry.Sun);
        init => Queue = Chosen.Match(Some: entry => Queue.Replaced(entry with { Sun = value }), None: Queue);
    }

    // --- [EDITS]

    public DarkroomState Tooled(Option<PictureTool> tool)
        => this with {
            View = View with {
                Tool = tool,
                Region = tool.Bind(static held => held switch {
                    PictureTool.Frame frame => Some(frame.Ratio),
                    PictureTool.Light or PictureTool.Strip or PictureTool.Compare or PictureTool.Stops => None,
                })
                    .Map(ratio => ratio.Area(Picture.Frame.Map(static frame => frame.Camera.Pixels).IfNone(Size.Empty))) || View.Region,
            },
        };

    public IO<DarkroomState> Taking(Seq<FilePath> files)
        => files.FoldM(this, static (room, file) =>
            from extension in IO.lift(file.Extension.ToFin(Fault.Of(UIReason.Unfit, file)))
            let named = extension.To()
            from taken in room.Effect.Bind(effect => effect.Read(new FileSetting(file, named))).Match(
                Some: effect => IO.lift(room.Stack.Applied(new EffectEdit.Replace(effect)).Map(stack => room with { Stack = stack })),
                None: () => (toSeq(LutFormat.Items).Exists(format => string.Equals(format.Extension, named, StringComparison.OrdinalIgnoreCase)),
                        string.Equals(named, ".json", StringComparison.OrdinalIgnoreCase)) switch {
                            (true, _) => IO.lift(EffectCatalog.Standard.Kinds.Choose(static kind => kind is EffectKind<ColorLut> table ? Some(table) : None).Head
                                .ToFin(Fault.Of(UIReason.Missing, typeof(ColorLut)))
                                .Bind(kind => room.Stack.Applied(new EffectEdit.Insert(new Effect<ColorLut>(Guid.CreateVersion7(), kind, kind.State with { Lut = file.To() }))))
                                .Map(stack => room with { Stack = stack })),
                            (false, true) => use(() => File.OpenRead(file.To()))
                                .Bind(stream => IO.liftAsync(env => JsonSerializer.DeserializeAsync(stream, EffectCatalog.Standard.Info, env.Token).AsTask()))
                                .Bind(chain => IO.lift(Optional(chain).ToFin(Fault.Of(UIReason.Unreadable, file))
                                    .Bind(read => LookLibrary.Validated(room.Looks.Looks.Add(new Look.Stack(Guid.CreateVersion7(), Path.GetFileNameWithoutExtension(file.To()), LookPlace.Document, read))))))
                                .Map(looks => room with { Looks = looks })
                                .Bracket(),
                            (false, false) => IO.fail<DarkroomState>(Fault.Of(UIReason.Unfit, file)),
                        })
            select taken);

    // --- [SOURCES]

    public static StateSource<DarkroomState> Of(RhinoDoc doc) => Of(doc, Moded(doc, StateSource.Held(new DarkroomView()), Atom(Option<(Guid Viewport, Guid Mode)>.None)));

    private static StateSource<DarkroomState> Of(RhinoDoc doc, StateSource<DarkroomView> view)
        => StateSource.Join(
            DarkroomEffect.Of(doc), LookLibrary.Of(doc), RenderQueue.Of(doc), QueueRun.Of(doc), PictureReading.Of(doc, view), view,
            (stack, looks, queue, run, picture, shown) => new DarkroomState(doc, stack, looks, queue, run, picture, shown),
            static room => (room.Stack, room.Looks, room.Queue, room.Run, room.Picture, room.View));

    private static StateSource<DarkroomView> Moded(RhinoDoc doc, StateSource<DarkroomView> view, Atom<Option<(Guid Viewport, Guid Mode)>> replaced)
        => view with {
            Write = commit =>
                from written in view.Write(commit)
                from shown in view.Read
                from held in replaced.ValueIO
                from moded in (shown.Head.Bind(static next => next.Tool).Bind(static tool => tool switch {
                    PictureTool.Compare { Against: CompareSide.Model { Mode: var mode } } => Some(mode),
                    PictureTool.Compare or PictureTool.Light or PictureTool.Strip or PictureTool.Stops or PictureTool.Frame => None,
                }), held) switch {
                    ( { IsSome: true } wanted, _) => Viewports.Edit(doc, new ViewportSet.One(new ViewportTarget.Active()), viewport =>
                            from kept in replaced.SwapIO(prior => prior || Some((viewport.Id, viewport.DisplayMode.Id)))
                            from shows in wanted.Traverse(mode => IO.lift(() => Displayed(viewport, mode))).As()
                            select unit,
                        new Redraw.AllViews()).Map(static _ => unit),
                    (_, { IsSome: true } kept) => kept.Traverse(prior => Viewports.Edit(doc, new ViewportSet.One(new ViewportTarget.Id(prior.Viewport)),
                            viewport => IO.lift(() => Displayed(viewport, prior.Mode)), new Redraw.AllViews())
                        .Bind(_ => replaced.SwapIO(static _ => None))).As().Map(static _ => unit),
                    _ => unitIO,
                }
                select unit,
        };

    private static Fin<Unit> Displayed(RhinoViewport viewport, Guid mode)
        => Optional(DisplayModeDescription.GetDisplayMode(mode)).ToFin(Fault.Of(UIReason.Missing, mode)).Map(found => ignore(viewport.DisplayMode = found));

    // --- [READERS]

    private sealed record FileSetting(FilePath File, string Extension) : EffectReader<Option<Effect>> {
        public override Option<Effect> Read<T>(Effect<T> effect)
            => Property.Derived<T>()
                .Choose(property => property switch {
                    Property<T, Option<string>> path when path.Domain(effect.State) is Domain<Option<string>>.File { Rules.Kinds: var kinds }
                        && kinds.Exists(kind => kind.Extensions.Exists(held => string.Equals(held, Extension, StringComparison.OrdinalIgnoreCase)))
                        => path.Write.Bind(write => write(effect.State, Some(File.To())).ToOption()),
                    _ => None,
                })
                .Head
                .Map(state => (Effect)(effect with { State = state }));
    }
}
