using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Linq.Expressions;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using Darkroom.Grading;
using Darkroom.Output.Proofs;
using Darkroom.Queue;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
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

[SmartEnum<string>]
internal sealed partial class ExportKind {
    public static readonly ExportKind Lut = new(nameof(Lut), static () => Under(static edit => edit.Lut), static edit => new OutputExport.Lut(edit.Lut));
    public static readonly ExportKind StMap = new(nameof(StMap), static () => [], static _ => new OutputExport.StMap());
    public static readonly ExportKind Legend = new(nameof(Legend), static () => Under(static edit => edit.Legend), static edit => new OutputExport.Legend(edit.Legend));
    public static readonly ExportKind Proof = new(nameof(Proof), static () => [Property.Of(static (ExportEdit edit) => edit.Proof)], static edit => new OutputExport.Proof(edit.Proof));

    [UseDelegateFromConstructor]
    public partial Seq<Property<ExportEdit>> Settings();

    [UseDelegateFromConstructor]
    public partial OutputExport Export(ExportEdit edit);

    private static Seq<Property<ExportEdit>> Under<T>(Expression<Func<ExportEdit, T>> settings) where T : notnull
        => Property.Derived<T>().Map(property => property.Under(Property.Of(settings))).Strict();
}

internal sealed record ExportEdit(ExportKind Type, EffectLut Lut, LegendChoice Legend, ProofPaper Proof);

internal closed record OutputExport {
    internal sealed record Lut(EffectLut Table) : OutputExport {
        internal static Lut Default { get; } = new(new EffectLut().BoundedBy(PixelExtent.Validated(TexturePool.MaximumExtent, TexturePool.MaximumExtent).ThrowIfFail()));
    }
    internal sealed record StMap : OutputExport;
    internal sealed record Reference(string Name, LightingSetup Setup) : OutputExport {
        internal IO<PixelFrame> Rendered(PixelExtent extent)
            => MetalRenderer.Default.Bind(renderer => renderer.Rendered(new Picture.Generated(extent, new ProceduralField.ReferencePicture(Setup.Picture)), extent))
                .Map(static frame => frame.As(frame.Content.Encoded(ColorEncoding.LinearSrgb)));

        internal FileMetadata Described(FileMetadata metadata)
            => metadata with {
                Fields = metadata.Fields.Add(nameof(Reference), Name).Add(nameof(LightingSetup), JsonSerializer.Serialize(Setup, LightingSetup.Json)),
            };
    }
    internal sealed record Legend(LegendChoice Choice) : OutputExport;
    internal sealed record Proof(ProofPaper Paper) : OutputExport;

    [Description("What the name of its file ends on")]
    internal NamePart Part
        => this switch {
            Lut => NamePart.Create("look"),
            StMap => NamePart.Create("lens"),
            Reference => NamePart.Create("light"),
            Legend => NamePart.Create("legend"),
            Proof => NamePart.Create("proof"),
        };

    public Option<FileExtension> Extension
        => this switch {
            Lut { Table.Format.Extension: var extension } => FileExtension.From(extension).ToOption(),
            StMap or Reference => Some(OutputTarget.Exr.Suffix),
            Proof => Some(FileExtension.Create(".pdf")),
            Legend => None,
        };

    [Description("Whether it is written beside a frame of this camera and moment")]
    internal bool Fits(CameraView camera, EffectChain stack, SequenceNumber moment)
        => this switch {
            StMap => HasLensMap(camera, stack),
            Proof => moment == SequenceNumber.MinValue,
            Lut or Reference or Legend => false,
        };

    internal long EstimatedBytes(Size extent)
        => long.CreateSaturating((Int128)extent.Width * extent.Height * (this is Proof ? 3 : 4 * sizeof(float)));

    // --- [RUNS]

    public IO<Unit> Run(RhinoDoc doc)
        => DocumentGrade.WorkedStack(doc).Bind(stack => this switch {
            Legend { Choice: var choice } => Printed(doc, stack, choice),
            Proof =>
                from workspace in Workspace.Read(doc)
                from entry in IO.lift(workspace.Chosen.ToFin(Fault.Of(FinishingReason.Missing, nameof(QueuedRender))))
                from grade in IO.lift(entry.Stack(workspace.Looks, workspace.Grade.Stack))
                from newest in KeptFrames.At(entry.Id, 0)
                from kept in IO.lift(newest.ToFin(Fault.Of(FinishingReason.Missing, entry.Label)))
                from written in Saved(doc, stream => KeptFrames.Reading(doc, kept, KeptSize.Print, print =>
                    Encoded(print, grade, stream, entry.Print, entry.Caption(workspace.Looks, workspace.Grade.ActiveLook, workspace.Grade.Stack))))
                select written,
            Lut or StMap or Reference => Saved(doc, stream => Encoded(doc, stack, stream, report: Some<Func<Seq<string>, IO<Unit>>>(
                static effects => IO.lift(() => RhinoApp.WriteLine(Wording.LutOmitted(effects, LocalText.Culture))).OnMainThread))),
        });

    private IO<Unit> Saved(RhinoDoc doc, Func<Stream, IO<Unit>> encode)
        => from extension in IO.lift(Extension.ToFin(Fault.Of(FinishingReason.Missing, this)))
           from document in IO.lift(() => doc.SavedFile).OnMainThread
           from path in Prompt.Of(Wording.Write(LocalText.Culture, "Export.FilePrompt"),
               new FileRequest(new FileRules(FileChoice.Save) { Kinds = [(GetType().Name, [extension.To()])] }) {
                   Default = document.Bind(path => new Stem.DocumentName().Of(Some(path)).ToOption().Map(stem => path.Folder[stem, extension].To())),
               }).Ask(doc)
           from written in FilePublication.Write(path, encode, FileWriteMode.Overwrite)
           select written;

    // --- [ENCODING]

    internal IO<Unit> Encoded(RhinoDoc doc, EffectChain stack, Stream stream, Option<CameraView> camera = default,
        Option<Func<Seq<string>, IO<Unit>>> report = default, Option<Rectangle> window = default)
        => this switch {
            Lut { Table: var table } =>
                from run in GradeEffect.Run(Some(doc), stack)
                from extent in Framed(doc)
                from context in run.Context(extent)
                from graph in stack.Graph(new Picture.Frame(), context, run.Files)
                let omitted = graph.Omitted.Map(static effect => effect.Kind.Name).Distinct().Strict()
                from reported in report.Filter(_ => !omitted.IsEmpty).Traverse(tell => tell(omitted)).As()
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
                    Fields = metadata.Fields.Add(nameof(StMap), "R=U G=V A=valid; pixel centers; lower-left UV origin"),
                }, Some(shown))
                select written,
            Reference reference =>
                from extent in Framed(doc)
                from frame in reference.Rendered(extent)
                from written in Exr(doc, stream, frame, ExrChannels.Rgb, reference.Described)
                select written,
            Legend or Proof => IO.fail<Unit>(Fault.Of(FinishingReason.Missing, this)),
        };

    [Description("What goes beside a frame, from that frame. A caption heads a proof")]
    internal IO<Unit> Encoded(RenderedView print, EffectChain stack, Stream stream, Option<PrintResolution> resolution, Seq<string> caption)
        => this is Proof { Paper: var paper }
            ? ProofSheet.Written(print, stack, stream, resolution, caption, paper)
            : Encoded(print.Document, stack, stream, Some(print.Camera), window: print.Window);

    private static IO<Unit> Exr(RhinoDoc doc, Stream stream, PixelFrame pixels, ExrChannels channels, Func<FileMetadata, FileMetadata> described,
        Option<CameraView> camera = default)
        => OutputTarget.Metadata(doc, camera).Bind(metadata => new PictureFile.Exr([new(None, pixels, channels)],
            OutputDepth.Float32, ExrCompression.Zip, Multipart: false).Write(described(metadata), stream));

    internal static Seq<Effect<LensProfile>> Lenses(EffectChain stack)
        => toSeq(stack.Effects.OfType<Effect<LensProfile>>()).Filter(static lens => lens.Runs).Strict();

    internal static IO<CameraView> MapCamera(RhinoDoc doc)
        => from extent in RenderSize.Rendering.Read(doc)
           from view in RenderView.Rendering(doc)
           from sized in IO.lift(view.Sized(extent))
           select sized;

    internal static bool HasLensMap(CameraView view, EffectChain stack)
        => view.Lens is CameraLens.Perspective
            && Lenses(stack).ForAll(static lens => lens.Plain && lens.Mix.Value is 1f);

    internal static IO<PixelFrame> Coordinates(CameraView view, EffectChain stack, PixelExtent extent, Option<Rectangle> window = default)
        => from projection in IO.lift(view.Imaging.Bind(static camera =>
               camera.Rectilinear.ToFin(Fault.Of(FinishingReason.Missing, nameof(LensProjection.Rectilinear)))))
           let lenses = Lenses(stack)
           from valid in IO.lift(Fault.Unless(lenses.ForAll(static lens => lens.Plain && lens.Mix.Value is 1f), RhinoReason.Unsupported, nameof(LensProfile)))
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
           let lensView = new LensProjection.Rectilinear(grid, projection.Window, projection.Distortion)
           let warp = new Warp(lenses.Rev().Map<WarpMap>(lens => lens.State.Map(lensView))) { Sampler = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp) }
           let pass = (Picture)new Picture.Generated(grid, new ProceduralField.STMap(warp, grid))
           let local = output == grid ? pass : new Picture.Point(new Picture.Filtered(pass, new ImageFilter.Crop(cropped)), new ColorTransform.Affine(
               Matrix4x4.CreateScale((float)grid.Width / output.Width, (float)grid.Height / output.Height, 1f)
               * Matrix4x4.CreateTranslation(-(float)left / output.Width, -(float)(grid.Height - cropped.Bottom) / output.Height, 0f)))
           from coordinates in MetalRenderer.Default.Bind(renderer => renderer.Rendered(local, output))
           select coordinates;

    private static IO<Unit> Printed(RhinoDoc doc, EffectChain stack, LegendChoice choice)
        => from run in GradeEffect.Run(Some(doc), stack)
           from bands in choice.Bands(stack.Formation, run)
           from printed in IO.lift(() => bands.Iter(static band => RhinoApp.WriteLine(LocalText.Of(
               "{0:+0.00;-0.00} to {1:+0.00;-0.00} stops: {2:0.###} {3:0.###} {4:0.###}", band.Low, band.High, band.Color.X, band.Color.Y, band.Color.Z).Local))).OnMainThread
           select printed;

    private static IO<PixelExtent> Framed(RhinoDoc doc) => RenderSize.Rendering.Read(doc).Bind(static size => IO.lift(PixelExtent.Validated(size.Width, size.Height)));

    // --- [COMMANDS]

    public static CommandDefinition Command { get; } = new("DarkroomExport", static run => {
        Property<ExportEdit> type = Property.Of(static (ExportEdit edit) => edit.Type);
        Preference<ExportEdit> stored = Preference.Of(SettingsNode.Of(run.Command), type.Cons(toSeq(ExportKind.Items).Bind(static kind => kind.Settings())),
            new ExportEdit(ExportKind.Lut, Lut.Default.Table, new LegendChoice(), new ProofPaper()));
        return from held in stored.Read
               from chosen in (Prompt.Edit(Wording.Write(LocalText.Culture, "Export.Prompt"), held, static edit => edit) with {
                   Properties = edit => type.Cons(edit.Type.Settings()),
               }).Ask(run.Document)
               from kept in stored.Write(chosen)
               from ran in chosen.Type.Export(chosen).Run(run.Document)
               select ran;
    });
}
