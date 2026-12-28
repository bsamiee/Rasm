using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.Xml;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CaptureOutput {
    public sealed record Pdf(IterableNE<PdfSource> Pages, PageText Text) : CaptureOutput {
        public bool Layers { get; init; }
    }

    public sealed record Svg(IterableNE<PageSource> Pages, PageText Text) : CaptureOutput;

    public sealed record Pictures(IterableNE<PictureSource> Sources, FileExtension Extension) : CaptureOutput {
        private static readonly FrozenDictionary<FileExtension, ImageFormat> s_formats = new (string Extension, ImageFormat Format)[] {
            (".png", ImageFormat.Png), (".jpg", ImageFormat.Jpeg), (".jpeg", ImageFormat.Jpeg), (".tif", ImageFormat.Tiff), (".tiff", ImageFormat.Tiff), (".bmp", ImageFormat.Bmp),
        }.ToFrozenDictionary(static row => FileExtension.Create(row.Extension), static row => row.Format);

        public Option<Func<Bitmap, Option<double>, Stream, IO<Unit>>> Encode { get; init; }

        internal Fin<Func<Bitmap, Option<double>, Stream, IO<Unit>>> Encoder
            => Encode.Match(
                Some: static stated => Fin.Succ(stated),
                None: () => s_formats.TryGetValue(Extension, out ImageFormat? format)
                    ? Fin.Succ<Func<Bitmap, Option<double>, Stream, IO<Unit>>>((bitmap, density, stream) => IO.lift(() => {
                        _ = density.Iter(dots => bitmap.SetResolution((float)dots, (float)dots));
                        bitmap.Save(stream, format);
                    }))
                    : Fault.Of(RhinoReason.Unsupported, Extension));
    }

    public sealed record Video(VideoSource Source, VideoSettings Settings, FileExtension Extension) : CaptureOutput;
}

public closed record CaptureDestination {
    public sealed record Files(FileOutput Output) : CaptureDestination;

    public sealed record Streams(Func<int, IO<Stream>> Open) : CaptureDestination;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Captures {

    internal static Fin<T> Pixels<T>(object source, Func<PixelView, T> read, NativeEntry<rhino_rows> capture, params ReadOnlySpan<object?> held)
        => Native.Rows<rhino_pixels, Fin<T>>(source, pixels => PixelView.Read(pixels, read), capture, held)
            .Bind(images => images.Head.ToFin(Fault.Of(RhinoReason.Missing, source))).Bind(identity);

    internal static unsafe Fin<T> Image<T>(object source, ViewInfo view, rhino_view_capture request, Func<rhino_view_image, Fin<T>> read, DisplayModeDescription? draft = null)
        => Native.Rows<rhino_view_image, Fin<T>>(source, read, rows => {
            rhino_view_capture capture = request with { view = Viewed(view), draft = draft is null ? null : (DisplayAttrsMgrListDesc*)ModeStore.Pointer(draft) };
            return HostNative.rhino_view_capture_read(&capture, *rows);
        }, view, draft).Bind(images => images.Head.ToFin(Fault.Of(RhinoReason.Missing, source))).Bind(identity);

    public static unsafe rhino_render_view Viewed(ViewInfo view)
        => new() {
            viewport = (ON_Viewport*)Interop.NativeNonConstPointer(view.Viewport),
            blur = (rhino_focal_blur)view.FocalBlurMode,
            blur_distance = view.FocalBlurDistance,
            blur_aperture = view.FocalBlurAperture,
            blur_jitter = view.FocalBlurJitter,
            blur_samples = view.FocalBlurSampleCount,
        };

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

    public static IO<Unit> Save(RhinoDoc doc, PictureSource source, FilePath file)
        => (from extension in IO.lift(file.Extension.ToFin(Fault.Of(RhinoReason.Unsupported, file)))
            from planned in Planned(doc, new CaptureOutput.Pictures(IterableNE.singleton(source), extension))
            from written in planned.Items switch {
                [var item] => Publish(item, file, extension, FileWriteMode.Overwrite, Durability.ContentAndDirectory),
                var many => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, many.Count)),
            }
            select written).Bracket();

    public static IO<Seq<T>> Each<T>(RhinoDoc doc, PictureSource source, Func<Bitmap, Option<double>, IO<T>> body)
        => source.Shots(doc).Bind(shots => shots.MapM(shot => shot.Bind(taken => body(taken.Bitmap, taken.Density)).Bracket())).Bracket();

    private static IO<(FileExtension Extension, Seq<Either<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>> Items)> Planned(RhinoDoc doc, CaptureOutput output)
        => output switch {
            CaptureOutput.Pdf pdf => IO.pure((FileExtension.Create(".pdf"), Seq(Left<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>(stream =>
                PdfSource.Written(doc, pdf, stream))))),
            CaptureOutput.Svg svg => Paged(doc, svg.Pages).Map(pages => (FileExtension.Create(".svg"),
                pages.Map(page => Left<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>(stream =>
                    page.Drawn(Drawing, svg.Text).Bind(xml => IO.lift(() => xml.Save(stream))))))),
            CaptureOutput.Pictures pictures =>
                from encode in IO.lift(pictures.Encoder)
                from shots in pictures.Sources.MapM(source => source.Shots(doc))
                select (pictures.Extension, shots.Flatten().Map(shot =>
                    Left<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>(stream => shot.Bind(taken => encode(taken.Bitmap, taken.Density, stream))))),
            CaptureOutput.Video video => IO.pure((video.Extension,
                Seq(Right<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>(staged => video.Source.Recorded(doc, staged, video.Settings))))),
        };

    private static IO<XmlDocument> Drawing(ViewCaptureSettings settings) {
        return from ordered in IO.lift(() => ignore((settings.HeaderText, settings.FooterText) = (Overridden(settings.HeaderText), Overridden(settings.FooterText))))
               from drawn in Calls.Of(() => ViewCapture.CaptureToSvg(settings)).OnMainThread
               from root in IO.lift(() => Conversions.Required(drawn.DocumentElement))
               from sized in IO.lift(() => Seq((Side: "width", Dots: settings.MediaSize.Width), (Side: "height", Dots: settings.MediaSize.Height)).Iter(side =>
                   root.SetAttribute(side.Side, string.Create(CultureInfo.InvariantCulture, $"{UnitsNet.Length.FromInches(side.Dots / settings.Resolution).DtpPoints.ToDouble()}pt"))))
               select drawn;

        static string Overridden(string words) => Conversions.Unset(Conversions.Present(words).Map(static text => $"\u202D{text}\u202C"));
    }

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

    private static IO<Seq<PrintedPage>> Paged(RhinoDoc doc, IterableNE<PageSource> pages) => pages.MapM(page => page.Pages(doc)).Map(static planned => planned.Flatten());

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
