using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Grading;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Effects.Optics;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Media;
using Rasm.Storage.Files;
using Rhino;
using Wacton.Unicolour;

namespace Darkroom.Output.Formats;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LegendChoice([property: Range(-24f, 0f)] float Low = -16f, [property: Range(0f, 16f)] float High = 8f,
    [property: Range(2, 65536)] int Samples = 4096) {
    public IO<Seq<(Vector4 Color, float Low, float High)>> Bands(ImageFormation formation, StackRun run)
        => Rendered(formation.View.FalseColored(), formation, run).Map(rendered => ViewTransform.Bands(MemoryMarshal.Cast<float, Vector4>(rendered.Block), Low, High));

    public IO<Seq<double>> Response(ImageFormation formation, StackRun run)
        => Rendered(formation.View, formation, run)
            .Map(rendered => toSeq(Enumerable.Range(0, rendered.Size.Width))
                .Map(index => (double)Vector3.Dot(run.Working.Luminance, rendered.View.Span[0, index].AsVector3())).Strict());

    public IO<ColorRamp> Ramp(ImageFormation formation, StackRun run)
        => Bands(formation, run).Map(ColorRamp (bands) => new ColorRamp.Stepped(bands.Map(band => new RampStop(
            new Unicolour(ColourSpace.Rgb, band.Color.X, band.Color.Y, band.Color.Z),
            Fraction.Clamped((band.Low - Low) / (High - Low))))));

    private IO<PixelFrame> Rendered(ToneMapping view, ImageFormation formation, StackRun run)
        => from range in IO.lift(Fault.Unless(float.IsFinite(Low) && float.IsFinite(High) && Low < High, RhinoReason.OutOfRange, (Low, High)))
           from transform in IO.lift(view.Transform(run.Working, formation.Shown(run.Display)))
           from samples in IO.lift(PixelExtent.Validated(Samples, 1))
           from rendered in MetalRenderer.Default.Bind(renderer => renderer.Rendered(transform.Legend(new ColorEncoding(run.Working, new Transfer.Linear()), Low, High, samples), samples))
           select rendered;
}

internal sealed record ReferenceChoice(ReferencePreset Preset, Option<ReferenceDistribution> Distribution = default, [property: Range(0, int.MaxValue)] int Seed = 0)
    : IDomains<ReferenceChoice> {
    public static Seq<DomainRule<ReferenceChoice>> Domains { get; } = [
        DomainRule.Of(static (ReferenceChoice choice) => choice.Preset, static _ => ReferencePreset.Items),
        DomainRule.Of(static (ReferenceChoice choice) => choice.Distribution, static _ => ReferenceDistribution.Items),
    ];

    internal IO<PixelFrame> Rendered(PixelExtent extent)
        => MetalRenderer.Default.Bind(renderer => renderer.Rendered(new Picture.Generated(extent, new ProceduralField.ReferenceScene(
                Distribution.Map(distribution => distribution.Ranges.Drawn(Seed)).IfNone(Preset.Lighting), Seed)), extent))
            .Map(static frame => frame.As(frame.Content.Encoded(ColorMetadata.LinearSrgb.Encoding)));

    internal FileMetadata Described(FileMetadata metadata)
        => metadata with {
            Fields = Distribution.Match(
            Some: distribution => metadata.Fields.Add(nameof(ReferenceDistribution), distribution.ToString()),
            None: () => metadata.Fields.Add(nameof(ReferencePreset), Preset.ToString())).Add(nameof(Seed), Seed.ToString(CultureInfo.InvariantCulture))
        };
}

internal closed record OutputExport {
    internal sealed record Lut(EffectLut Table) : OutputExport {
        internal static Lut Default { get; } = new(new EffectLut().BoundedBy(PixelExtent.Validated(TexturePool.MaximumExtent, TexturePool.MaximumExtent).ThrowIfFail()));
    }
    internal sealed record StMap : OutputExport;
    internal sealed record Reference(ReferenceChoice Choice) : OutputExport;
    internal sealed record Legend(LegendChoice Choice) : OutputExport;

    public Option<FileExtension> Extension
        => this switch {
            Lut { Table.Format.Extension: var extension } => FileExtension.From(extension).ToOption(),
            StMap or Reference => Some(OutputTarget.Exr.Suffix),
            Legend => None,
        };

    // --- [RUNS]

    public IO<Unit> Run(RhinoDoc doc)
        => EffectList.State<GradeEffect, EffectChain>(doc).Bind(stack => this switch {
            Legend { Choice: var choice } => Printed(doc, stack, choice),
            Lut or StMap or Reference =>
                from extension in IO.lift(Extension.ToFin(Fault.Of(FinishingReason.Missing, this)))
                from document in IO.lift(() => Conversions.Present(doc.Path).Traverse(static path => FilePath.From(path)).As()).OnMainThread
                from entered in Prompt.Of(Wording.Write(LocalText.Culture, "Export.FilePrompt"),
                    new ValueRequest<string>(new Domain<string>.File(new FileRules(FileChoice.Save) { Kinds = [(GetType().Name, [extension.To()])] })) {
                        Default = document.Bind(path => new Stem.DocumentName().Of(Some(path)).ToOption().Map(stem => path.Folder[stem, extension].To())),
                    }).Ask(doc)
                from path in IO.lift(FilePath.From(Path.HasExtension(entered.Value) ? entered.Value : entered.Value + extension.To())
                    .Bind(path => Fault.Unless(path.Extension == Some(extension), RhinoReason.Mismatched, extension).Map(_ => path)))
                from written in FilePublication.Write(path, stream => Encoded(doc, stack, stream, report: Some<Func<Seq<string>, IO<Unit>>>(
                    static effects => IO.lift(() => RhinoApp.WriteLine(Wording.LutOmitted(effects, LocalText.Culture))).OnMainThread)), FileWriteMode.Overwrite)
                select written,
        });

    public IO<Seq<string>> OmittedForLut(RhinoDoc doc, EffectChain stack) => this is Lut ? LutGraph(doc, stack).Map(Omitted) : IO.pure(Seq<string>());

    public IO<Unit> WriteTo(RhinoDoc doc, EffectChain stack, FilePath path, FileWriteMode mode) => FilePublication.Write(path, stream => Encoded(doc, stack, stream), mode);

    // --- [ENCODING]

    internal IO<Unit> Encoded(RhinoDoc doc, EffectChain stack, Stream stream, Option<CameraView> camera = default,
        Option<Func<Seq<string>, IO<Unit>>> report = default, Option<Rectangle> window = default)
        => this switch {
            Lut { Table: var table } =>
                from graph in LutGraph(doc, stack)
                from reported in report.Traverse(tell => Omitted(graph) is { IsEmpty: false } omitted ? tell(omitted) : unitIO).As()
                from renderer in MetalRenderer.Default
                from baked in table.Baked(graph, renderer)
                from metadata in OutputTarget.Metadata(doc)
                from encode in IO.lift(table.Format.Encode(baked, metadata.Software.IfNone(nameof(DarkroomPlugIn)), metadata))
                from written in encode(stream)
                select written,
            StMap =>
                from view in camera.Match(Some: IO.pure, None: () => MapCamera(doc))
                from shown in IO.lift(window.Map(view.Cropped).IfNone(() => view))
                from extent in IO.lift(PixelExtent.Validated(shown.Pixels.Width, shown.Pixels.Height))
                from coordinates in Coordinates(view, stack, extent, window)
                from written in Exr(doc, stream, coordinates, ExrChannels.Rgba, metadata => metadata with {
                    Fields = metadata.Fields.Add(nameof(StMap), "R=U G=V B=valid A=valid; pixel centers; lower-left UV origin"),
                }, Some(shown))
                select written,
            Reference { Choice: var choice } =>
                from extent in Framed(doc)
                from frame in choice.Rendered(extent)
                from written in Exr(doc, stream, frame, ExrChannels.Rgb, choice.Described)
                select written,
            Legend => IO.fail<Unit>(Fault.Of(FinishingReason.Missing, this)),
        };

    private static IO<Unit> Exr(RhinoDoc doc, Stream stream, PixelFrame pixels, ExrChannels channels, Func<FileMetadata, FileMetadata> described,
        Option<CameraView> camera = default)
        => OutputTarget.Metadata(doc, camera).Bind(metadata => new ImageFile.Exr([new(None, pixels, channels)],
            OutputDepth.Float32, ExrCompression.Zip, Multipart: false).Write(described(metadata), stream));

    internal static Seq<Effect<LensProfile>> Lenses(EffectChain stack)
        => toSeq(stack.Effects.OfType<Effect<LensProfile>>()).Filter(static lens => lens.Runs).Strict();

    internal static IO<CameraView> MapCamera(RhinoDoc doc)
        => from extent in RenderFraming.Extent.Read(doc)
           from view in RenderView.Rendering.Read(doc)
           from sized in IO.lift(view.Sized(extent))
           select sized;

    internal static bool HasLensMap(CameraView view, EffectChain stack)
        => view.Pose.Lens is CameraLens.Perspective or CameraLens.TwoPoint
            && Lenses(stack).ForAll(static lens => lens.Plain && lens.Mix is 1f);

    internal static IO<PixelFrame> Coordinates(CameraView view, EffectChain stack, PixelExtent extent, Option<Rectangle> window = default)
        => from projection in IO.lift(view.Imaging.Bind(static camera =>
               camera.Rectilinear.ToFin(Fault.Of(FinishingReason.Missing, nameof(Projection.Rectilinear)))))
           let lenses = Lenses(stack)
           from valid in IO.lift(Fault.Unless(lenses.ForAll(static lens => lens.Plain && lens.Mix is 1f), RhinoReason.Unsupported, nameof(LensProfile)))
           let region = window.IfNone(() => new Rectangle(System.Drawing.Point.Empty, view.Pixels))
           from inside in IO.lift(view.Cropped(region))
           from native in IO.lift(PixelExtent.Validated(region.Width, region.Height))
           let output = native.Fitted(extent)
           let across = (double)output.Width / region.Width
           let down = (double)output.Height / region.Height
           from grid in IO.lift(PixelExtent.Validated(int.CreateSaturating(double.Round(view.Pixels.Width * across, MidpointRounding.ToEven)),
               int.CreateSaturating(double.Round(view.Pixels.Height * down, MidpointRounding.ToEven))))
           let left = int.Min(grid.Width - output.Width, (int)double.Round(region.Left * across, MidpointRounding.ToEven))
           let top = int.Min(grid.Height - output.Height, (int)double.Round(region.Top * down, MidpointRounding.ToEven))
           let cropped = new Rectangle(left, top, output.Width, output.Height)
           let lensView = new Projection.Rectilinear(grid, projection.Window, projection.Distortion)
           let identity = new CoordinateMap.Planar(Matrix3x2.Identity, new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp))
           let maps = lenses.Map(lens => lens.State.Map(lensView)).Strict()
           let map = maps.Head.Map(first => maps.Tail.Fold(first, static (prior, lens) => new CoordinateMap.Composed(prior, lens))).IfNone(identity)
           let pass = (Picture)new Picture.Generated(grid, new ProceduralField.STMap(map, grid))
           let local = output == grid ? pass : new Picture.Point(new Picture.Filtered(pass, new ImageFilter.Crop(cropped)), new ColorTransform.Affine(
               Matrix4x4.CreateScale((float)grid.Width / output.Width, (float)grid.Height / output.Height, 1f)
               * Matrix4x4.CreateTranslation(-(float)left / output.Width, -(float)(grid.Height - cropped.Bottom) / output.Height, 0f)))
           from coordinates in MetalRenderer.Default.Bind(renderer => renderer.Rendered(local, output))
           select coordinates;

    private static IO<EffectGraph> LutGraph(RhinoDoc doc, EffectChain stack)
        => from run in GradeEffect.Definition.Run(Some(doc), stack)
           from extent in Framed(doc)
           from context in run.Context(extent)
           from graph in stack.Graph(new Picture.Frame(), context, run.Files)
           select graph;

    private static Seq<string> Omitted(EffectGraph graph) => graph.Omitted.Map(static effect => effect.Kind.Name).Distinct().Strict();

    private static IO<Unit> Printed(RhinoDoc doc, EffectChain stack, LegendChoice choice)
        => from run in GradeEffect.Definition.Run(Some(doc), stack)
           from bands in choice.Bands(stack.Formation, run)
           from printed in IO.lift(() => bands.Iter(static band => RhinoApp.WriteLine(LocalText.Of(
               "{0:+0.00;-0.00} to {1:+0.00;-0.00} stops: {2:0.###} {3:0.###} {4:0.###}", band.Low, band.High, band.Color.X, band.Color.Y, band.Color.Z).Local))).OnMainThread
           select printed;

    private static IO<PixelExtent> Framed(RhinoDoc doc) => RenderFraming.Extent.Read(doc).Bind(static size => IO.lift(PixelExtent.Validated(size.Width, size.Height)));

    // --- [COMMANDS]

    public static Seq<CommandDefinition> Commands { get; } = [
        Asked("DarkroomExportLut", "Export.LutPrompt", Lut.Default.Table, static table => new Lut(table)),
        Asked("DarkroomExportStMap", "Export.StMapPrompt", new StMap(), static map => map),
        Asked("DarkroomExportReference", "Export.ReferencePrompt", new ReferenceChoice(ReferencePreset.Default), static choice => new Reference(choice)),
        Asked("DarkroomFalseColorLegend", "Export.LegendPrompt", new LegendChoice(), static choice => new Legend(choice)),
    ];

    private static CommandDefinition Asked<TChoice>(string name, string promptKey, TChoice fallback, Func<TChoice, OutputExport> export) where TChoice : notnull
        => new(name, run => {
            Seq<Property<TChoice>> properties = Property.Derived<TChoice>();
            Preference<TChoice> stored = run.Stored(properties, fallback);
            return from held in stored.Read
                   from chosen in (Stages.Edit(held, Wording.Write(LocalText.Culture, promptKey), static choice => choice)
                       with { Properties = properties }).Ask(run.Document)
                   from kept in stored.Write(chosen)
                   from ran in export(chosen).Run(run.Document)
                   select ran;
        });
}
