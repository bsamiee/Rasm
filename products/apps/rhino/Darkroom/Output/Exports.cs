using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Catalog;
using Darkroom.Chain;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Metal;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;
using Rhino;
using Rhino.Input.Custom;
using Rhino.Render.PostEffects;

namespace Darkroom.Output;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ExportFile(FileExtension Extension, Func<Stream, IO<Unit>> Encode);

internal sealed record LutChoice(int Size, float Low, float Span, Gamut Gamut, Transfer Transfer, LutFormat Format) {
    public static LutChoice Default { get; } = new(Size: 33, Low: -10f, Span: 20f, Gamut.StandardRgb, new Transfer.Linear(), LutFormat.Cube);

    public IO<ColorTransform> Bake(Seq<(ColorTransform Color, float Mix)> steps, Gamut working)
        => PassEncoder.Bake(
            LutSpace.Of(working, LogCurve.Allocation(Low, Low + Span, float.Exp2(Low))), Size,
            lattice => steps.Fold(lattice, static (input, step) => BlendingMode.Normal.Mixed(input, new PixelPass.Point(input, step.Color), step.Mix, []).IfNone(input)),
            working, new ColorEncoding(Gamut, Transfer));
}

internal sealed record ReferenceChoice(ReferencePreset Preset, Option<ReferenceDistribution> Distribution, int Seed) {
    public static ReferenceChoice Default { get; } = new(ReferencePreset.Softbox, Distribution: None, Seed: 0);
}

internal sealed record OutputEdit(OutputCapture Capture, int Current) {
    private Option<OutputTarget> Target => toSeq(Capture.Targets).At(Current);

    public Seq<OptionSpec<StageStep<OutputEdit, OutputCapture>>> Options(RhinoDoc doc, StageTransitions<OutputEdit, OutputCapture> transitions)
        => [
            OptionSpec.Of("Add", OptionType.List(toSeq(TargetFile.Items), static file => file.Key), TargetFile.Png, file =>
                transitions.Advance(new OutputEdit(Capture with { Targets = Capture.Targets.Add(OutputTarget.Default.Retyped(file)) }, Capture.Targets.Count))),
            Exports.Literal(doc, "Folder", Capture.Folder.ToValue(), text => OutputFolder.Validated(text).Map(held => this with { Capture = Capture with { Folder = held } }), transitions),
            Exports.Literal(doc, nameof(Stem), Capture.Stem.ToValue(), text => Stem.Validated(text).Map(held => this with { Capture = Capture with { Stem = held } }), transitions),
            OptionSpec.Of(nameof(Capture.Overwrite), OptionType.Toggle(LabelPair.NoYes), Capture.Overwrite, overwrite => transitions.Advance(this with { Capture = Capture with { Overwrite = overwrite } })),
            .. Capture.Targets.IsEmpty ? [] : Seq(OptionSpec.Of(nameof(Target), OptionType.Integer(1, Capture.Targets.Count), Current + 1, index => transitions.Advance(this with { Current = index - 1 }))),
            .. Target.ToSeq().Bind(target => Targeted(target, transitions)),
        ];

    private Seq<OptionSpec<StageStep<OutputEdit, OutputCapture>>> Targeted(OutputTarget target, StageTransitions<OutputEdit, OutputCapture> transitions)
        => [
            OptionSpec.Plain("Remove", None, hidden: false, _ => transitions.Advance(new OutputEdit(Capture with { Targets = Capture.Targets.RemoveAt(Current) }, int.Max(Current - 1, 0)))),
            OptionSpec.Of(nameof(target.FileFormat), OptionType.List(toSeq(TargetFile.Items), static file => file.Key), target.FileFormat, file => Edited(transitions, target.Retyped(file))),
            OptionSpec.Of(nameof(target.Alpha), OptionType.Toggle(LabelPair.NoYes), target.Alpha, alpha => Edited(transitions, target with { Alpha = alpha })),
            OptionSpec.Of(nameof(target.ColorDepth), OptionType.List(target.FileFormat.Depths, static depth => depth.Key), target.ColorDepth, depth => Edited(transitions, target with { ColorDepth = depth })),
            .. target.FileFormat == TargetFile.Exr
                ? Seq(OptionSpec.Of(nameof(target.Codec), OptionType.List(toSeq(ExrCompression.Items), static codec => codec.Key), target.Codec, codec => Edited(transitions, target with { Codec = codec })))
                : [],
            OptionSpec.Of(nameof(target.Reader), OptionType.List(Option<LayerReader>.None.Cons(toSeq(LayerReader.Items).Map(Some)), static reader => reader.Map(static held => held.Key).IfNone(LabelPair.OffOn.Off)),
                target.Reader, reader => Edited(transitions, target with { Reader = reader })),
            OptionSpec.Of(nameof(target.Position), OptionType.Toggle(LabelPair.NoYes), target.Position, position => Edited(transitions, target with { Position = position })),
            OptionSpec.Of(nameof(target.Quality), OptionType.Integer(1, 100), target.Quality, quality => Edited(transitions, target with { Quality = quality })),
        ];

    private IO<StageStep<OutputEdit, OutputCapture>> Edited(StageTransitions<OutputEdit, OutputCapture> transitions, OutputTarget target)
        => transitions.Advance(this with { Capture = Capture with { Targets = Capture.Targets.SetItem(Current, target) } });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Exports {

    // --- [COMMANDS]

    public static Seq<PlugInCommand> Commands { get; } = [
        new CommandDefinition<CommandInput.Run>("DarkroomExportLut", new CommandInput.Run(static (doc, _, _) => Exported(doc, Lut))),
        new CommandDefinition<CommandInput.Run>("DarkroomExportStMap", new CommandInput.Run(static (doc, _, _) => Exported(doc, StMap))),
        new CommandDefinition<CommandInput.Run>("DarkroomExportReference", new CommandInput.Run(static (doc, _, _) => Exported(doc, Reference))),
        new CommandDefinition<CommandInput.Run>("DarkroomFalseColorLegend", new CommandInput.Run(static (doc, _, _) => Legend(doc))),
        new CommandDefinition<CommandInput.Run>("DarkroomOutput", new CommandInput.Run(static (doc, _, _) => Captured(doc))),
    ];

    // --- [EXPORTS]

    private static IO<Unit> Exported(RhinoDoc doc, Func<RhinoDoc, PixelExtent, FileMetadata, IO<ExportFile>> export)
        => from extent in SaveSource.Extent(doc)
           from metadata in SaveSource.Metadata(doc, DarkroomPlugIn.Clock)
           from file in export(doc, extent, metadata)
           from saved in IO.lift(() => Conversions.Present(doc.Path))
           from suggested in IO.lift(saved.Traverse(path => new Stem.DocumentName().Of(Some(path)).Map(stem => Path.Join(Path.GetDirectoryName(path), $"{stem}{file.Extension}"))).As())
           from picked in Getters.Text(doc, new EntryRequest<GetString, string, string>("File to write") { Default = suggested }, literal: true, static entered => IO.pure(entered.Value))
           from path in IO.lift(OutputPath.Of(picked))
           from written in FilePublication.Write(path, overwrite: true, stream => file.Encode(stream))
           select written;

    private static IO<ExportFile> Lut(RhinoDoc doc, PixelExtent extent, FileMetadata metadata)
        => from state in ChainState.Read(doc)
           from integration in DarkroomPlugIn.Integration
           let context = ChainScene.Default.Context(extent, [], None, integration) with { Lights = Some(new SceneLights(None, [], [])) }
           from graph in state.Graph(new PixelPass.Frame(), context)
           let colors = graph.Steps.Filter(step => graph.Context.Formed || step.Stage is PostEffectType.Early)
               .Choose(static step => step.Pass is PixelPass.Point point && ReferenceEquals(point.Input, step.Input) && point.Transform.Statistics.IsEmpty ? Some((point.Transform, step.Mix)) : None)
           from chosen in Getters.Stages<LutChoice, LutChoice>(LutChoice.Default, (choice, transitions) => Getters.Choice(doc, new GetterRequest<GetOption, StageStep<LutChoice, LutChoice>>("LUT to export") {
               Accept = transitions.Accept with { Nothing = Some(new NothingEntry<StageStep<LutChoice, LutChoice>>(None, transitions.Done(choice))) },
               Options = [
                   OptionSpec.Of(nameof(choice.Size), OptionType.Integer(2, 256), choice.Size, size => transitions.Advance(choice with { Size = size })),
                   OptionSpec.Of(nameof(choice.Low), OptionType.Number(-24d, 16d), choice.Low, low => transitions.Advance(choice with { Low = (float)low })),
                   OptionSpec.Of(nameof(choice.Span), OptionType.Number(1d, 40d), choice.Span, span => transitions.Advance(choice with { Span = (float)span })),
                   OptionSpec.Of(nameof(choice.Gamut), OptionType.List(Gamut.Known, static gamut => gamut.Configuration.Rgb.Name), choice.Gamut, gamut => transitions.Advance(choice with { Gamut = gamut })),
                   Literal(doc, nameof(Transfer), choice.Transfer.ToValue(), text => Transfer.Read(text).Map(transfer => choice with { Transfer = transfer }), transitions),
                   OptionSpec.Of(nameof(choice.Format), OptionType.List(toSeq(LutFormat.Items), static format => format.Key), choice.Format, format => transitions.Advance(choice with { Format = format })),
               ],
           }))
           from table in Getters.Await(doc, "Baking LUT", None, _ => chosen.Bake(colors, context.Working))
           from encode in IO.lift(chosen.Format.Encode(table, Session.PlugIn.Name, metadata))
           from extension in IO.lift(FileExtension.Validated(chosen.Format.Extension))
           select new ExportFile(extension, encode);

    private static IO<ExportFile> StMap(RhinoDoc doc, PixelExtent extent, FileMetadata metadata)
        => from state in ChainState.Read(doc)
           from lens in IO.lift(state.Values.State(EntryKey.TypeOwner(EffectKinds.s_lens.Id), LensProfile.Default))
           from scene in ChainScene.Sourced(doc, extent, None, [])
           from rendering in IO.lift(scene.Camera.Bind(static camera => camera.Rectilinear).ToFin(Fault.Of(DarkroomReason.Missing, nameof(Projection.Rectilinear))))
           from coordinates in PassEncoder.Rendered(new PixelPass.Generated(extent, new ProceduralField.STMap(lens.Map(rendering), extent)), extent)
           let image = new ImageFile.Exr([new ExrLayer<PixelFrame>(None, coordinates, ExrChannels.Coordinates)], OutputDepth.Float32, OutputTarget.Default.Codec, None, Multipart: false)
           select new ExportFile(TargetFile.Exr.Extension, stream => image.Write(metadata, stream));

    private static IO<ExportFile> Reference(RhinoDoc doc, PixelExtent extent, FileMetadata metadata)
        => from chosen in Getters.Stages<ReferenceChoice, ReferenceChoice>(ReferenceChoice.Default, (choice, transitions) => Getters.Choice(doc, new GetterRequest<GetOption, StageStep<ReferenceChoice, ReferenceChoice>>("Reference image to export") {
            Accept = transitions.Accept with { Nothing = Some(new NothingEntry<StageStep<ReferenceChoice, ReferenceChoice>>(None, transitions.Done(choice))) },
            Options = [
                OptionSpec.Of(nameof(choice.Preset), OptionType.List(toSeq(ReferencePreset.Items), static preset => preset.Key), choice.Preset, preset => transitions.Advance(choice with { Preset = preset, Distribution = None })),
                OptionSpec.Of(nameof(choice.Distribution), OptionType.List(Option<ReferenceDistribution>.None.Cons(toSeq(ReferenceDistribution.Items).Map(Some)), static distribution => distribution.Map(static held => held.Key).IfNone(LabelPair.OffOn.Off)),
                    choice.Distribution, distribution => transitions.Advance(choice with { Distribution = distribution })),
                OptionSpec.Of(nameof(choice.Seed), OptionType.Integer(0, int.MaxValue), choice.Seed, seed => transitions.Advance(choice with { Seed = seed })),
            ],
        }))
           let lighting = chosen.Distribution.Map(distribution => distribution.Rolled(chosen.Seed)).IfNone(chosen.Preset.Lighting)
           from frame in PassEncoder.Rendered(new PixelPass.Generated(extent, new ProceduralField.ReferenceScene(lighting, chosen.Seed)), extent)
           let image = new ImageFile.Exr([new ExrLayer<PixelFrame>(None, frame, ExrChannels.Rgb)], OutputDepth.Float32, OutputTarget.Default.Codec, Some(ChainScene.Working.Gamut), Multipart: false)
           select new ExportFile(TargetFile.Exr.Extension, stream => image.Write(metadata, stream));

    // --- [LEGEND]

    private static IO<Unit> Legend(RhinoDoc doc)
        => from extent in SaveSource.Extent(doc)
           from state in ChainState.Read(doc)
           from integration in DarkroomPlugIn.Integration
           from formation in IO.lift(state.Values.State(EntryKey.TypeOwner(EffectKinds.s_imageFormation.Id), ImageFormation.Default))
           let context = ChainScene.Default.Context(extent, [], None, integration)
           let stops = (Low: -16f, High: 8f)
           from view in IO.lift(formation.View.SwitchPartially(@default: static _ => ToneMapping.AgXFalseColor.Default, agXFalseColor: static held => held).Transform(context, formation.Device))
           from samples in IO.lift(PixelExtent.Validated(4096, 1))
           from rendered in PassEncoder.Rendered(view.Legend(new ColorEncoding(context.Working, new Transfer.Linear()), stops.Low, stops.High, samples), samples)
           from printed in IO.lift(() => ViewTransform.Bands(MemoryMarshal.Cast<float, Vector4>(rendered.Block), stops.Low, stops.High).Iter(static band =>
               RhinoApp.WriteLine(LocalText.Of("{0:+0.00;-0.00} to {1:+0.00;-0.00} stops: {2:0.###} {3:0.###} {4:0.###}", band.Low, band.High, band.Color.X, band.Color.Y, band.Color.Z).Local))).OnUiThread()
           select printed;

    // --- [CAPTURE]

    private static IO<Unit> Captured(RhinoDoc doc)
        => from capture in OutputCapture.Read(doc)
           from edited in Getters.Stages<OutputEdit, OutputCapture>(new OutputEdit(capture, 0), (edit, transitions) => Getters.Choice(doc, new GetterRequest<GetOption, StageStep<OutputEdit, OutputCapture>>("Output targets") {
               Accept = transitions.Accept with { Nothing = Some(new NothingEntry<StageStep<OutputEdit, OutputCapture>>(None, transitions.Done(edit.Capture))) },
               Options = edit.Options(doc, transitions),
           }))
           from written in edited.Written(doc)
           select written;

    // --- [ENTRIES]

    internal static OptionSpec<StageStep<TStage, TValue>> Literal<TStage, TValue>(
        RhinoDoc doc, string caption, string current, Func<string, Fin<TStage>> parsed, StageTransitions<TStage, TValue> transitions)
        => OptionSpec.Plain(caption, Conversions.Present(current), hidden: false, _ => Getters.Text(
            doc,
            new EntryRequest<GetString, string, StageStep<TStage, TValue>>(caption) {
                Accept = new() { Nothing = Some(new NothingEntry<StageStep<TStage, TValue>>(Conversions.Present(current), parsed(current).Match(Succ: transitions.Replace, Fail: transitions.Retry))) },
            },
            literal: true,
            entered => parsed(entered.Value).Match(Succ: transitions.Advance, Fail: transitions.Retry)));
}
