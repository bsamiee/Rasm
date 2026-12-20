using System.Drawing;
using System.Runtime.Versioning;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport.Output;

// --- [MODELS] --------------------------------------------------------------------------

public closed record CaptureOutput {
    public sealed record Pdf(IterableNE<PdfSource> Pages, PageText Text) : CaptureOutput {
        public bool Layers { get; init; }
    }

    public sealed record Svg(IterableNE<PageSource> Pages, PageText Text) : CaptureOutput;

    public sealed record Pictures(IterableNE<PictureSource> Sources, FileExtension Extension, Func<Bitmap, Option<double>, Stream, IO<Unit>> Encode) : CaptureOutput;

    public sealed record Video(VideoSource Source, VideoSettings Settings, FileExtension Extension) : CaptureOutput;
}

public closed record CaptureDestination {
    public sealed record Files(FileOutput Output) : CaptureDestination;

    public sealed record Streams(Func<int, IO<Stream>> Open) : CaptureDestination;
}

[SupportedOSPlatform("macos")]
public sealed record ViewportCapture(ViewportTarget Target, CameraView Camera, Guid Mode) {
    public ViewportCapture(CaptureRegistration registration, Guid mode)
        : this(new ViewportTarget.Id(registration.Viewport), registration.Camera, mode)
        => Registration = Some(registration);

    private Option<CaptureRegistration> Registration { get; }

    public IO<T> Read<T>(RhinoDoc doc, Func<PixelView, T> read, Option<FrameMask> mask = default) => Read(doc, read, draft: null, mask);

    public IO<T> Read<T>(RhinoDoc doc, DisplayModeDefinition definition, Func<PixelView, T> read, Option<ModeTable> basis = default, Option<FrameMask> mask = default)
        => ModeStore.Preview(Mode, definition, basis, draft => Read(doc, read, draft, mask));

    public IO<T> Read<T>(RhinoDoc doc, Guid owner, DisplayModeDefinition definition, Func<PixelView, T> read, Option<FrameMask> mask = default)
        => DisplayModes.Preview(owner, definition, draft => Read(doc, read, draft, mask));

    public IO<Seq<T>> Read<T>(RhinoDoc doc, IterableNE<Option<FrameMask>> passes, Func<Option<FrameMask>, PixelView, T> read)
        => Projected(doc, (viewport, projection) => toSeq(passes).MapM(pass =>
            IO.lift(() => Captured(doc, viewport, projection, held => read(pass, held), draft: null, pass))));

    private IO<T> Read<T>(RhinoDoc doc, Func<PixelView, T> read, DisplayModeDescription? draft, Option<FrameMask> mask)
        => Projected(doc, (viewport, projection) => IO.lift(() => Captured(doc, viewport, projection, read, draft, mask)));

    private IO<T> Projected<T>(RhinoDoc doc, Func<Guid, ViewportInfo, IO<T>> read)
        => Registration.Match(
            Some: held => IO.lift(Fault.Unless(Camera == held.Camera && Target == new ViewportTarget.Id(held.Viewport), RhinoReason.Mismatched, Target))
                >> held.Project(doc, projection => read(held.Viewport, projection)),
            None: () => Viewports.With(doc, Target, row =>
                use(IO.lift(() => Camera.In(Viewports.Units(doc, row.Viewport)).Projection(row.Id))).Bind(projection => read(row.Id, projection))));

    private unsafe Fin<T> Captured<T>(RhinoDoc doc, Guid viewport, ViewportInfo projection, Func<PixelView, T> read, DisplayModeDescription? draft, Option<FrameMask> mask)
        => Captures.Pixels(this, read, rows => Native.Sent(mask.Map(static pass => pass.NativeRequest), request =>
            HostNative.rhino_viewport_capture_image(doc.RuntimeSerialNumber, viewport, (void*)Interop.NativeNonConstPointer(projection), Mode,
                draft is null ? null : (void*)ModeStore.Pointer(draft), request, *rows)), projection, draft);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Captures {

    internal static unsafe Fin<T> Pixels<T>(object source, Func<PixelView, T> read, NativeEntry<rhino_rows> capture, params ReadOnlySpan<object?> held)
        => Native.Rows<rhino_pixels, Fin<T>>(source, pixels => PixelView.Read(pixels, read), capture, held)
            .Bind(images => images.Head.ToFin(Fault.Of(RhinoReason.Missing, source))).Bind(identity);

    // --- [OUTPUTS]

    public static IO<Seq<(OutputName Name, FilePath Path)>> Save(RhinoDoc doc, CaptureOutput output, CaptureDestination destination)
        => Planned(doc, output).Bind(planned => destination switch {
            CaptureDestination.Files { Output: var files } =>
                from names in IO.lift(files.Names(planned.Extension, planned.Items.Count))
                from rows in files.Resolve(doc, names)
                from published in (rows, planned.Items) switch {
                    ([var single], [var item]) => Publish(item, single.Path, planned.Extension, files.Mode, Durability.ContentAndDirectory),
                    _ => rows.Zip(planned.Items)
                        .MapM(pair => Staged(pair.Second, planned.Extension, pair.First.Path.Folder, Durability.Content)
                            .Map(path => (Staged: path, Target: pair.First.Path)))
                        .Bind(staged => FilePublication.Together(staged, files.Mode)),
                }
                select rows,
            CaptureDestination.Streams { Open: var open } => planned.Items.Map((item, index) =>
                open(index).Using(stream => Streamed(item, planned.Extension, stream)))
                    .IterM(identity).Map(static _ => Seq<(OutputName Name, FilePath Path)>()),
        }).Bracket();

    public static IO<Unit> Print(RhinoDoc doc, IterableNE<PageSource> pages, PageText text, string printer, int copies = 1)
        => (from valid in IO.lift(Fault.Unless(copies > 0, RhinoReason.OutOfRange, copies))
            from planned in Paged(doc, pages)
            from present in IO.lift(Fault.Unless(!planned.IsEmpty, RhinoReason.Missing, printer))
            from settings in planned.MapM(page => page.Decorated(text))
            from printed in Calls.Accepted(() => ViewCapture.SendToPrinter(printer, [.. settings], copies)).OnMainThread
            select printed).Bracket();

    public static IO<Seq<T>> Each<T>(RhinoDoc doc, PictureSource source, Func<Bitmap, Option<double>, IO<T>> body)
        => source.Shots(doc).Bind(shots => shots.MapM(shot => shot.Bind(taken => body(taken.Bitmap, taken.Density)).Bracket())).Bracket();

    private static IO<(FileExtension Extension, Seq<Either<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>> Items)> Planned(RhinoDoc doc, CaptureOutput output)
        => output switch {
            CaptureOutput.Pdf pdf => IO.pure((FileExtension.Create(".pdf"), Seq(Left<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>(stream =>
                from file in Calls.Of(static () => FilePdf.Create()).OnMainThread
                from added in toSeq(pdf.Pages).IterM(page => page.Added(doc, file, pdf).OnMainThread)
                from written in IO.lift(() => file.Write(stream)).OnMainThread
                select written)))),
            CaptureOutput.Svg svg => Paged(doc, svg.Pages).Map(pages => (FileExtension.Create(".svg"),
                pages.Map(page => Left<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>(stream =>
                    page.Decorated(svg.Text).Bind(settings => Calls.Of(() => ViewCapture.CaptureToSvg(settings)).OnMainThread).Bind(xml => IO.lift(() => xml.Save(stream))))))),
            CaptureOutput.Pictures pictures => toSeq(pictures.Sources).MapM(source => source.Shots(doc)).Map(shots => (pictures.Extension, shots.Flatten().Map(shot =>
                Left<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>(stream => shot.Bind(taken => pictures.Encode(taken.Bitmap, taken.Density, stream)))))),
            CaptureOutput.Video video => IO.pure((video.Extension,
                Seq(Right<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>(staged => video.Source.Recorded(doc, staged, video.Settings))))),
        };

    private static IO<Unit> Streamed(Either<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>> item, FileExtension extension, Stream stream)
        => item.Match(
            Left: encode => encode(stream),
            Right: _ => IO.lift(static () => FolderPath.From(Path.GetTempPath()))
                .Bind(temp => Staged(item, extension, temp, Durability.Atomic)
                    .Bind(path => IO.lift(() => File.OpenRead(path.To()))
                        .Using(source => IO.liftAsync(env => source.CopyToAsync(stream, env.Token).ToUnit()))))
                .Bracket());

    private static IO<FilePath> Staged(Either<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>> item, FileExtension extension, FolderPath folder,
        Durability durability)
        => from path in use(() => folder[NamePart.Create(Guid.CreateVersion7().ToString("N")), extension],
               static path => IO.lift(() => File.Delete(path.To()))
                   | @catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => unitIO))
           from written in Publish(item, path, extension, FileWriteMode.CreateNew, durability).Bracket()
           select path;

    private static IO<Unit> Publish(Either<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>> item, FilePath path, FileExtension extension,
        FileWriteMode mode, Durability durability)
        => item.Match(
            Left: encode => FilePublication.Write(path, encode, mode, durability),
            Right: write => FilePublication.WritePath(path, write, mode, durability, Some(extension)));

    private static IO<Seq<PrintedPage>> Paged(RhinoDoc doc, IterableNE<PageSource> pages) => toSeq(pages).MapM(page => page.Pages(doc)).Map(static planned => planned.Flatten());

    // --- [SCOPES]

    public static IO<T> Clean<T>(RhinoDoc doc, ViewportSet views, IO<T> body)
        => (from rows in Viewports.Resolve(doc, views)
            from unselected in Preference.Shared(doc, typeof(Selection), Preference.Of(Selection.Read(doc), held => held.Select(doc, SelectionChange.Replaced)))
                .Held(Selection.Empty)
            from bare in rows.IterM(row => Seq(ViewportLook.Grid, ViewportLook.Axes, ViewportLook.ConstructionZAxis, ViewportLook.WorldAxes).IterM(look =>
                Preference.Shared(doc, (row.Id, look), look.Of(doc, row.Target)).Held(value: false)))
            from inactive in Viewports.Views(rows).Choose(static view => Optional(view as RhinoPageView)).IterM(page =>
                Preference.Shared(doc, page.RuntimeSerialNumber, Preference.Of(IO.lift(() => Conversions.Present(page.ActiveDetailId)), detail => Viewports.Activate(page, detail)))
                    .Held(None))
            from value in body
            select value).Bracket();
}
