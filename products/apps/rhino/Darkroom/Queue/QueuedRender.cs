using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using System.Text.Json.Serialization;
using Darkroom.Looks;
using Darkroom.Pictures;
using NodaTime;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Render;
using UnitsNet.Units;

namespace Darkroom.Queue;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Clay([property: Range(0f, 1f)] float Albedo = 0.8f, [property: Range(0f, 1f)] float Roughness = 0.5f) {
    public static Guid Provider { get; } = new(0x1E61FAC0, 0xCB0C, 0x4245, 0xA2, 0x99, 0x03, 0x46, 0x4E, 0x5F, 0x6E, 0xDC);

    public MaterialOverride Material => MaterialOverride.Clay(Provider, Albedo, Roughness);
}

internal sealed record AnimationSeries(AnimationSequence Sequence, [property: Range(1d, 240d)] double Rate = 24d) {
    public Option<CameraView> Opening { get; init; }

    internal NodaTime.Duration Duration => NodaTime.Duration.FromSeconds(Count / Rate);

    internal bool Moves => Sequence.Kind is not AnimationKind.Sun;

    public int Count => Sequence.Count;

    public Option<SunWindow> Sun => Sequence.Kind is AnimationKind.Sun sun ? Some(sun.Window) : None;

    public AnimationSeries Sunned(SunWindow window)
        => Sequence.Kind is AnimationKind.Sun sun
            ? this with { Sequence = Sequence with { Kind = sun with { Window = window } } }
            : this;
}

internal sealed record QueuedRender([property: Key] Guid Id, RenderView View) {
    public Option<string> Name { get; init; }
    public Option<Guid> Look { get; init; }
    public bool Active { get; init; } = true;
    public RenderSize Size { get; init; } = new RenderSize.Viewport();
    [JsonIgnore]
    public Option<PrintResolution> Print => Size is RenderSize.Fixed { Print: var print } ? print : None;
    public RenderRegion Region { get; init; } = new RenderRegion.Full();
    [Unit(RatioUnit.DecimalFraction)] public double Overscan { get; init; }
    public Option<Clay> Clay { get; init; }
    public Option<RenderQuality> Quality { get; init; }
    public Option<Guid> Environment { get; init; }
    public Option<LocalDateTime> Sun { get; init; }
    public Option<AnimationSeries> Series { get; init; }
    public Option<CameraFraming> Framing { get; init; }
    public Option<UnitRect> Subject { get; init; }
    public Option<Guid> SourceId { get; init; }

    internal QueuedRender RenderIdentity() => this with { Series = Series.Map(static series => series with { Sequence = series.Sequence.Canonical() }) };

    public int Frames => Series.Map(static series => series.Count).IfNone(1);

    internal Option<CameraView> Opening => Series.Filter(static series => series.Moves).Bind(static series => series.Opening);

    internal IO<CameraView> Camera(RhinoDoc doc)
        => Opening.Match(Some: IO.pure, None: () => SourceCamera(doc)).Bind(camera => IO.lift(Framed(camera)));

    internal IO<CameraView> SourceCamera(RhinoDoc doc)
        => (View switch {
            RenderView.Named named => new CameraSource.Named(named.View) { Identity = SourceId },
            RenderView.Specific => SourceId.Map<CameraSource>(id => new CameraSource.Port(new ViewportTarget.Id(id)))
                .IfNone(() => View.Camera),
            RenderView.Active or RenderView.Snapshot => View.Camera,
        }).Read(doc);

    private Fin<CameraView> Framed(CameraView camera)
        => Framing.Filter(framing => framing.Fits(camera))
            .Map(framing => OutputCamera(camera).Bind(framing.Apply)).IfNone(() => camera);

    internal IO<CameraView> Camera(RhinoDoc doc, int moment)
        => from opening in Camera(doc)
           from camera in Series.Filter(static series => series.Moves).Map(series =>
               Motion(doc, series, opening).Bind(motion => IO.lift(motion.Frame(moment)))).IfNone(() => IO.pure(opening))
           from sized in IO.lift(OutputCamera(camera))
           select sized;

    internal Fin<CameraView> OutputCamera(CameraView camera)
        => Size is RenderSize.Fixed fixedSize ? camera.Sized(fixedSize.Pixels, Subject) : camera;

    internal IO<UnitRect> SourceArea(RhinoDoc doc, UnitRect area)
        => from source in Opening.Match(Some: IO.pure, None: () => SourceCamera(doc))
           from shown in Camera(doc, 0)
           let share = new Vector2((float)(shown.Window.Width / source.Window.Width), (float)(shown.Window.Height / source.Window.Height))
           select new UnitRect(Within(area.Low, share), Within(area.High, share));

    private static UnitPoint Within(UnitPoint at, Vector2 share) => UnitPoint.Clamped(UnitPoint.Center.Vector + (at.Vector - UnitPoint.Center.Vector) * share);

    internal IO<CameraSequence> Motion(RhinoDoc doc, AnimationSeries series, CameraView opening)
        => from origin in IO.lift(series.Opening.Map(Framed).IfNone(() => opening))
           from motion in series.Sequence.Resolve(doc, series.Rate, origin)
           select series.Sequence.Kind is AnimationKind.Keyframes && Framing.IsSome ? motion.Map(Framed) : motion;

    private IO<CameraSequence> SizedMotion(RhinoDoc doc, AnimationSeries series, Option<CameraView> opening)
        => opening.Match(Some: IO.pure, None: () => Camera(doc)).Bind(camera => Motion(doc, series, camera))
            .Map(motion => motion.Map(OutputCamera));

    internal IO<Seq<JobFrame>> Moments(RhinoDoc doc, Option<CameraView> opening = default)
        => Series.Match(
            Some: series => series.Moves
                ? SizedMotion(doc, series, opening).Bind(static motion => IO.lift(JobFrame.Of(motion)))
                : JobFrame.Of(doc, series.Sequence, series.Rate),
            None: static () => IO.pure(Seq<JobFrame>()));

    internal IO<(JobFrame Moment, Option<CameraView> Previous)> PreviewMoment(RhinoDoc doc, int index, Option<CameraView> opening)
        => Series.Match(
            Some: series => series.Moves ?
                from motion in SizedMotion(doc, series, opening)
                from moment in IO.lift(JobFrame.At(motion, index))
                from previous in index is 0 ? IO.pure(moment.Camera) : IO.lift(motion.Frame(index - 1)).Map(Some)
                select (moment, previous)
                : from moments in JobFrame.Of(doc, series.Sequence, series.Rate)
                  from selected in IO.lift(moments.At(index).ToFin(Fault.Of(RhinoReason.OutOfRange, index)))
                  select (selected, Option<CameraView>.None),
            None: () => IO.pure((new JobFrame(None, None), Option<CameraView>.None)));

    internal IO<RenderJob> JobFor(RhinoDoc doc)
        => from source in Source(doc)
           from environment in Environment.Traverse(id => Contents.Find<RenderEnvironment>(doc, id)).As()
           let resolved = this with { SourceId = None, View = source }
           from camera in Framing.IsSome || Subject.IsSome ? resolved.Camera(doc).Bind(framed => IO.lift(resolved.OutputCamera(framed))).Map(Some) : IO.pure(Option<CameraView>.None)
           from memory in IO.lift(static () => GC.GetGCMemoryInfo().TotalAvailableMemoryBytes)
           select resolved.Job with {
               Camera = camera,
               Tiles = Conversions.Present((Region, source) is (RenderRegion.Full, not RenderView.Snapshot),
                   PictureTiles.Within(memory / 4, GradedFrame.BytesPerPixel)),
           };

    internal IO<RenderView> Source(RhinoDoc doc)
        => SourceId.Match(Some: id => View switch {
            RenderView.Named named => NamedViews.Read(doc, id, named.View, static row => IO.pure<RenderView>(new RenderView.Named(row.Name))),
            RenderView.Specific => Viewports.With(doc, new ViewportTarget.Id(id), static row => IO.pure<RenderView>(new RenderView.Specific(row.Viewport.Name))).OnMainThread,
            RenderView.Active or RenderView.Snapshot => IO.pure(View),
        }, None: () => IO.pure(View));

    internal static IO<Option<Guid>> Identify(RhinoDoc doc, RenderView source)
        => (source switch {
            RenderView.Named named => NamedViews.Read(doc, named.View, static view => IO.pure(Conversions.Present(view.NamedViewId))),
            RenderView.Specific => Viewports.With(doc, source.Target, static view => IO.pure(Conversions.Present(view.Viewport.Id))),
            RenderView.Active or RenderView.Snapshot => IO.pure(Option<Guid>.None),
        }).OnMainThread;

    public RenderJob Job
        => new() {
            View = Some(View),
            Size = Some(Size),
            Start = (Region, Size) switch {
                (RenderRegion.Full, _) => new RenderStart.Full(),
                (RenderRegion.Share crop, RenderSize.Fixed) => new RenderStart.Region(View.Target, crop, RegionOutput.Enlarged),
                (RenderRegion.Action or RenderRegion.Title or RenderRegion.Share or RenderRegion.Pixels, _) => new RenderStart.Region(View.Target, Region),
            },
            Overscan = Overscan,
            Settings = [
                ChannelRequest.Including(GradedFrame.CaptureChannels),
                .. Quality.Map(static quality => quality.Chosen).IfNone([]),
                .. Environment.Map(RenderEnvironments.Throughout).ToSeq(),
                .. Sun.Map(static local => RenderSettingsSource.Part(static settings => settings.Sun, SunSite.Shining(local))).ToSeq(),
            ],
            Material = Clay.Map(static clay => clay.Material),
        };

    public string Label
        => Name.IfNone(() => View switch {
            RenderView.Active => nameof(RenderView.Active),
            RenderView.Specific { Viewport: var name } => name,
            RenderView.Named { View: var name } => name,
            RenderView.Snapshot { State: var name } => name,
        });

    public Fin<EffectChain> Stack(LookLibrary looks, EffectChain documentStack) => looks.Resolve(Look, documentStack);

    public Option<string> LookName(LookLibrary looks, Option<Guid> activeLook, EffectChain documentStack)
        => (Look.Bind(looks.Find) || activeLook.Bind(looks.Find)).Map(static look => look.Name)
            || looks.Matching(documentStack).Map(static look => look.Name);

    [Description("This view once more in each proportion, with its longest side, its look and every setting")]
    internal Seq<QueuedRender> InFormats(System.Drawing.Size pixels, params Seq<FrameRatio> ratios) {
        RenderSize.Fixed size = Size is RenderSize.Fixed stated ? stated : new RenderSize.Fixed(pixels);
        return ratios.Map(ratio => this with {
            Name = Some(Wording.Write(LocalText.Culture, "Views.FormatOf", ("view", Label), ("format", ratio.Title(LocalText.Culture)))),
            Size = size with { Pixels = FrameRatio.Within(int.Max(size.Pixels.Width, size.Pixels.Height), ratio.AspectAt(size.Pixels)) },
        }).Strict();
    }

    [Description("What a view states in place of the document: whether it does, then every setting of it")]
    internal static Seq<Property<QueuedRender>> Stated<T>(Expression<Func<QueuedRender, Option<T>>> part, T initial) where T : notnull {
        Property<QueuedRender, Option<T>> own = Property.Of(part);
        Property<QueuedRender> stated = own.Mapped(static held => held.IsSome, enabled => Conversions.Present(enabled, initial));
        return stated.Cons(Property.Derived<T>().Map(setting => setting.Under(own.Inside())));
    }

    public static QueuedRender Of(RenderView view) => new(Guid.CreateVersion7(), view);
}
