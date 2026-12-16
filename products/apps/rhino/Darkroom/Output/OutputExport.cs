using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Looks;
using Rasm.Data.Files;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Metal;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rhino;
using Wacton.Unicolour;

namespace Darkroom.Output;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ReferenceChoice(ReferencePreset Preset, Option<ReferenceDistribution> Distribution = default, [property: Range(0, int.MaxValue)] int Seed = 0);

internal sealed record LegendChoice([property: Range(-24f, 0f)] float Low = -16f, [property: Range(0f, 16f)] float High = 8f,
    [property: Range(2, 65536)] int Samples = 4096) {
    public static ImageFormation Formation(EffectChain stack)
        => stack.Effects.Choose(static effect => Optional(effect as Effect<ImageFormation>).Map(static held => held.State)).Head.IfNone(ImageFormation.Default);

    public IO<Seq<(Vector4 Color, float Low, float High)>> Bands(ImageFormation formation, StackRun run)
        => Rendered(formation.View.FalseColored(), formation, run).Map(rendered => ViewTransform.Bands(MemoryMarshal.Cast<float, Vector4>(rendered.Block), Low, High));

    public IO<Seq<double>> Response(ImageFormation formation, StackRun run)
        => Rendered(formation.View, formation, run)
            .Map(rendered => toSeq(MemoryMarshal.Cast<float, Vector4>(rendered.Block).ToArray()).Map(texel => (double)Vector3.Dot(run.Working.Luminance, texel.AsVector3())).Strict());

    public IO<ColorRamp> Ramp(ImageFormation formation, StackRun run)
        => Bands(formation, run).Map(ColorRamp (bands) => new ColorRamp.Stepped(bands.Map(band => new Stop(
            new ColorValue.Fixed(new Unicolour(ColourSpace.Rgb, band.Color.X, band.Color.Y, band.Color.Z)),
            Fraction.Clamped((High - Low) switch { > 0f and var span => (band.Low - Low) / span, _ => 0f })))));

    private IO<PixelFrame> Rendered(ToneMapping view, ImageFormation formation, StackRun run)
        => from transform in IO.lift(view.Transform(run.Working, formation.Shown(run.Display)))
           from samples in IO.lift(PixelExtent.Validated(Samples, 1))
           from rendered in PassEncoder.Rendered(transform.Legend(new ColorEncoding(run.Working, new Transfer.Linear()), Low, High, samples), samples)
           select rendered;
}

internal closed record OutputExport {
    internal sealed record Lut(EffectLut Table) : OutputExport;
    internal sealed record StMap : OutputExport;
    internal sealed record Reference(ReferenceChoice Choice) : OutputExport;
    internal sealed record Legend(LegendChoice Choice) : OutputExport;

    public Option<FileExtension> Extension
        => this switch {
            Lut { Table.Format.Extension: var extension } => FileExtension.From(extension).ToOption(),
            StMap or Reference => new OutputTarget.Exr(OutputDepth.Float32).Extension,
            Legend => None,
        };

    // --- [RUNS]

    public IO<Unit> Run(RhinoDoc doc)
        => this switch {
            Lut { Table: var table } => Filed(doc,
                from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
                from run in DarkroomEffect.Definition.Run(Some(doc), stack)
                from extent in Framed(doc)
                from context in run.Context(extent)
                from graph in stack.Graph(new PixelPass.Frame(), context, run.Files)
                from baked in table.Baked(graph)
                from noted in graph.Omitted switch {
                    [] => IO.pure(unit),
                    var omitted => IO.lift(fun(() => RhinoApp.WriteLine(LocalText.Of(
                        "The LUT leaves out {0}", string.Join(", ", omitted.Map(static effect => effect.Kind.Name).Distinct())).Local))).OnMainThread,
                }
                from metadata in OutputTarget.Metadata(doc)
                from plugIn in IO.lift(static () => Session.PlugIn)
                from encode in IO.lift(table.Format.Encode(baked, plugIn.Name, metadata))
                select encode),
            StMap => Filed(doc,
                from extent in Framed(doc)
                from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
                let lens = stack.Effects.Choose(static effect => Optional(effect as Effect<LensProfile>).Map(static held => held.State)).Head.IfNone(LensProfile.Default)
                from view in new CameraSource.Rendered().Read(doc)
                from camera in IO.lift(view.Sized(new Size(extent.Width, extent.Height)).Imaging)
                from rendering in IO.lift(camera.Rectilinear.ToFin(Fault.Of(DarkroomReason.Missing, nameof(Projection.Rectilinear))))
                from coordinates in PassEncoder.Rendered(new PixelPass.Generated(extent, new ProceduralField.STMap(lens.Map(rendering), extent)), extent)
                from metadata in OutputTarget.Metadata(doc)
                select Written(new ImageFile.Exr([new ExrLayer<PixelFrame>(None, coordinates, ExrChannels.Rgba)], OutputDepth.Float32, ExrCompression.Zip, Multipart: false), metadata)),
            Reference { Choice: var choice } => Filed(doc,
                from extent in Framed(doc)
                let lighting = choice.Distribution.Map(distribution => distribution.Rolled(choice.Seed)).IfNone(choice.Preset.Lighting)
                from frame in PassEncoder.Rendered(new PixelPass.Generated(extent, new ProceduralField.ReferenceScene(lighting, choice.Seed)), extent)
                from metadata in OutputTarget.Metadata(doc)
                select Written(new ImageFile.Exr(
                    [new ExrLayer<PixelFrame>(None, frame.As(frame.Content.Encoded(new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear()))), ExrChannels.Rgb)],
                    OutputDepth.Float32, ExrCompression.Zip, Multipart: false), metadata)),
            Legend { Choice: var choice } =>
                from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
                from run in DarkroomEffect.Definition.Run(Some(doc), stack)
                from bands in choice.Bands(LegendChoice.Formation(stack), run)
                from printed in IO.lift(() => bands.Iter(static band => RhinoApp.WriteLine(LocalText.Of(
                    "{0:+0.00;-0.00} to {1:+0.00;-0.00} stops: {2:0.###} {3:0.###} {4:0.###}", band.Low, band.High, band.Color.X, band.Color.Y, band.Color.Z).Local))).OnMainThread
                select printed,
        };

    private IO<Unit> Filed(RhinoDoc doc, IO<Func<Stream, IO<Unit>>> encode)
        => from extension in IO.lift(Extension.ToFin(Fault.Of(DarkroomReason.Missing, this)))
           from encoded in encode
           from document in IO.lift(() => Conversions.Present(doc.Path).Traverse(static path => FilePath.From(path)).As())
           from entered in Prompt.Of("File to write", new ValueRequest<string>(new Domain<string>.File(new FileRules(FileChoice.Save))) {
               Default = document.Bind(path => new Stem.DocumentName().Of(Some(path)).ToOption().Map(stem => path.Folder[stem, extension].To())),
           }).Ask(doc)
           from path in IO.lift(FilePath.From(entered.Value))
           from written in FilePublication.Write(path, encoded, FileWriteMode.Overwrite)
           select written;

    private static Func<Stream, IO<Unit>> Written(ImageFile image, FileMetadata metadata) => stream => image.Write(metadata, stream);

    private static IO<PixelExtent> Framed(RhinoDoc doc) => RenderFraming.Extent.Read(doc).Bind(static size => IO.lift(PixelExtent.Validated(size.Width, size.Height)));

    // --- [COMMANDS]

    public static Seq<CommandDefinition> Commands { get; } = [
        Asked("DarkroomExportLut", "LUT to export", new EffectLut(), static table => new Lut(table)),
        Asked("DarkroomExportStMap", "ST map to export", new StMap(), static map => map),
        Asked("DarkroomExportReference", "Reference image to export", new ReferenceChoice(ReferencePreset.Softbox), static choice => new Reference(choice)),
        Asked("DarkroomFalseColorLegend", "False color legend", new LegendChoice(), static choice => new Legend(choice)),
    ];

    private static CommandDefinition Asked<TChoice>(string name, string prompt, TChoice fallback, Func<TChoice, OutputExport> export) where TChoice : notnull
        => new(name, new CommandInput.Document(run => {
            Seq<Property<TChoice>> properties = Property.Derived<TChoice>();
            Preference<TChoice> stored = run.Stored(properties, fallback);
            return from held in stored.Read
                   from chosen in new Stages<TChoice, TChoice>(held, choice => Prompt.Of(
                           prompt, new ValueRequest<Unit>(new Domain<Unit>.Any()), _ => IO.pure<StageStep<TChoice, TChoice>>(new StageStep<TChoice, TChoice>.Done(choice))) with {
                       Accepts = new() { Nothing = new NothingEntry<StageStep<TChoice, TChoice>>(None, IO.pure<StageStep<TChoice, TChoice>>(new StageStep<TChoice, TChoice>.Done(choice))) },
                   }) { Properties = properties }.Ask(run.Document)
                   from kept in stored.Write(chosen)
                   from ran in export(chosen).Run(run.Document)
                   select ran;
        }));
}
