using System.Drawing;
using System.Drawing.Imaging;
using Rasm.Editing;
using Rasm.RhinoCommon.Display.Viewport;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union CaptureSource(ViewportCapture, PageCapture, VideoRecording, IO<Bitmap>) {
    internal IO<Seq<PrintedPage>> Pages(RhinoDoc doc)
        => this switch {
            PageCapture page => page.Pages(doc),
            ViewportCapture or VideoRecording or IO<Bitmap> or null => IO.fail<Seq<PrintedPage>>(Fault.Of(RhinoReason.Unsupported, nameof(PageCapture))),
        };

    internal IO<Seq<IO<(Bitmap Bitmap, Option<double> Density)>>> Shots(RhinoDoc doc)
        => this switch {
            ViewportCapture view => view.Pictures(doc),
            PageCapture page => page.Pages(doc).Map(static pages => pages.Map(static shown => shown.Picture).Strict()),
            IO<Bitmap> made => IO.pure(Seq(use(made).Map(static bitmap => (Bitmap: bitmap, Density: Option<double>.None)))),
            VideoRecording or null => IO.fail<Seq<IO<(Bitmap Bitmap, Option<double> Density)>>>(Fault.Of(RhinoReason.Unsupported, nameof(VideoRecording))),
        };
}

public sealed record CaptureFormat(FileExtension Extension) {
    public bool Layers { get; init; }

    public VideoSettings Video { get; init; } = new();

    public Option<Func<Bitmap, Option<double>, Stream, IO<Unit>>> Encode { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Captures {
    private static readonly FrozenDictionary<string, Func<RhinoDoc, CaptureFormat, Seq<CaptureSource>, IO<Seq<BlobSource>>>> s_formats =
        new (string Extension, Func<RhinoDoc, CaptureFormat, Seq<CaptureSource>, IO<Seq<BlobSource>>> Files)[] {
            ("pdf", Document), ("svg", Drawings), ("mp4", Film), ("m4v", Film), ("png", Pictures(ImageFormat.Png)), ("jpg", Pictures(ImageFormat.Jpeg)),
            ("jpeg", Pictures(ImageFormat.Jpeg)), ("tif", Pictures(ImageFormat.Tiff)), ("tiff", Pictures(ImageFormat.Tiff)), ("bmp", Pictures(ImageFormat.Bmp)),
        }.ToFrozenDictionary(static row => row.Extension, static row => row.Files, StringComparer.OrdinalIgnoreCase);

    // --- [SAVING]

    public static IO<Unit> Save(RhinoDoc doc, FilePath file, params Seq<CaptureSource> sources)
        => (from extension in IO.lift(file.Extension.ToFin(Fault.Of(RhinoReason.Unsupported, file)))
            from files in Files(doc, new CaptureFormat(extension), sources)
            from single in IO.lift(Fault.Unless(files.Count is 1, RhinoReason.Mismatched, files.Count))
            from written in FilePublication.Together(Seq((Target: file, Source: files[0])), FileWriteMode.Overwrite)
            select written).Bracket();

    public static IO<Seq<(OutputName Name, FilePath Path)>> Save(RhinoDoc doc, CaptureFormat format, FileOutput output, params Seq<CaptureSource> sources)
        => (from files in Files(doc, format, sources)
            from names in IO.lift(output.Names(format.Extension, files.Count))
            from rows in output.Resolve(doc, names)
            from published in FilePublication.Together(rows.Map(static row => row.Path).Zip(files), output.Mode)
            select rows).Bracket();

    public static IO<Unit> Save(RhinoDoc doc, CaptureFormat format, Func<int, IO<Stream>> open, params Seq<CaptureSource> sources)
        => Files(doc, format, sources).Bind(files => files.Map((file, index) => open(index).Using(stream => Copied(file, format.Extension, stream))).IterM(identity)).Bracket();

    public static IO<Seq<BlobSource>> Files(RhinoDoc doc, CaptureFormat format, params Seq<CaptureSource> sources)
        => format.Encode.Match(
            Some: encode => Encoded(doc, sources, encode),
            None: () => s_formats.TryGetValue(format.Extension.Name, out Func<RhinoDoc, CaptureFormat, Seq<CaptureSource>, IO<Seq<BlobSource>>>? files)
                ? files(doc, format, sources) : IO.fail<Seq<BlobSource>>(Fault.Of(RhinoReason.Unsupported, format.Extension)));

    public static IO<Seq<T>> Each<T>(RhinoDoc doc, CaptureSource source, Func<Bitmap, Option<double>, IO<T>> body)
        => source.Shots(doc).Bind(shots => shots.MapM(shot => shot.Bind(taken => body(taken.Bitmap, taken.Density)).Bracket())).Bracket();

    // --- [FORMATS]

    private static IO<Seq<PrintedPage>> Paged(RhinoDoc doc, Seq<CaptureSource> sources) => sources.MapM(source => source.Pages(doc)).Map(static pages => pages.Flatten().Strict());

    private static IO<Seq<BlobSource>> Document(RhinoDoc doc, CaptureFormat format, Seq<CaptureSource> sources)
        => IO.pure(Seq<BlobSource>(new BlobSource.Writer(stream => Paged(doc, sources).Bind(pages => PrintedPage.Written(pages, format.Layers, stream)).Bracket())));

    private static IO<Seq<BlobSource>> Drawings(RhinoDoc doc, CaptureFormat format, Seq<CaptureSource> sources)
        => Paged(doc, sources).Map(static pages => pages.Map<BlobSource>(static page =>
            new BlobSource.Writer(stream => page.Drawing.Bind(xml => IO.lift(() => xml.Save(stream))).Bracket())).Strict());

    private static IO<Seq<BlobSource>> Film(RhinoDoc doc, CaptureFormat format, Seq<CaptureSource> sources)
        => IO.pure(Seq<BlobSource>(new BlobSource.PathWriter(staged => VideoRecording.Written(doc, staged, format.Video, sources), Some(format.Extension))));

    private static Func<RhinoDoc, CaptureFormat, Seq<CaptureSource>, IO<Seq<BlobSource>>> Pictures(ImageFormat image)
        => (doc, _, sources) => Encoded(doc, sources, (bitmap, density, stream) => IO.lift(() => {
            density.Iter(dots => bitmap.SetResolution((float)dots, (float)dots));
            bitmap.Save(stream, image);
        }));

    private static IO<Seq<BlobSource>> Encoded(RhinoDoc doc, Seq<CaptureSource> sources, Func<Bitmap, Option<double>, Stream, IO<Unit>> encode)
        => sources.MapM(source => source.Shots(doc)).Map(shots => shots.Flatten().Map<BlobSource>(shot =>
            new BlobSource.Writer(stream => shot.Bind(taken => encode(taken.Bitmap, taken.Density, stream)).Bracket())).Strict());

    private static IO<Unit> Copied(BlobSource item, FileExtension extension, Stream stream)
        => item is BlobSource.Writer writer ? writer.Encode(stream) : (
            from staged in Scopes.Acquired(IO.lift(() => FolderPath.From(Path.GetTempPath()).Map(folder => folder[NamePart.Create(Guid.CreateVersion7().ToString("N")), extension])),
                static path => IO.lift(() => File.Delete(path.To())))
            from written in FilePublication.Together(Seq((Target: staged, Source: item)), FileWriteMode.CreateNew, Durability.Atomic)
            from copied in IO.lift(() => File.OpenRead(staged.To())).Using(source => IO.liftAsync(scope => source.CopyToAsync(stream, scope.Token).ToUnit()))
            select copied).Bracket();

    // --- [CLEANING]

    public static IO<T> Clean<T>(RhinoDoc doc, ViewportSet views, IO<T> body)
        => (from rows in Viewports.Resolve(doc, views)
            from unselected in Preference.Shared(doc, typeof(SelectionSet), Preference.Of(SelectionSet.Read(doc), held => held.Select(doc, SelectionChange.Replace)))
                .Held(SelectionSet.Empty)
            from bare in rows.IterM(row => Seq(ViewportLook.Grid, ViewportLook.Axes, ViewportLook.ConstructionZAxis, ViewportLook.WorldAxes).IterM(look =>
                Preference.Shared(doc, (row.Id, look), look.Of(doc, row.Target)).Held(value: false)))
            from inactive in Viewports.Views(rows).Choose(static view => Optional(view as RhinoPageView)).IterM(page =>
                Preference.Shared(doc, page.RuntimeSerialNumber, Preference.Of(IO.lift(() => Conversions.Present(page.ActiveDetailId)), detail => Viewports.Activate(page, detail)))
                    .Held(None))
            from value in body
            select value).Bracket();
}
