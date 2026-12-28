using System.ComponentModel;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A picture file on disk, or the bytes of one under the name they go by")]
public sealed record ImageLocation(string Name, Option<ReadOnlyMemory<byte>> Data = default) {
    [Description("Which picture of a file that stacks several, from 0")]
    public int Page { get; init; }

    public ImageLocation(string name, ReadOnlyMemory<byte> data) : this(name, Some(data)) { }

    public static implicit operator ImageLocation(string path) => new(path);
}

[Description("How the pixels of a file are taken")]
public sealed record ImageReading {
    [Description("Layer, ink or plane to take in place of the whole picture")]
    public Option<string> Layer { get; init; }

    [Description("Takes samples as the numbers they are, with no color profile and no gain map applied")]
    public bool Values { get; init; }

    [Description("Takes what a damaged or unfinished file holds, each frame naming its damage, in place of failing")]
    public bool Partial { get; init; }
}

[Description("An open picture file. Its header is read, and its pixels are as regions of a stream are asked for")]
public sealed record OpenedImage(FileMetadata Metadata, IO<Seq<string>> Layers, Func<ImageReading, IO<PixelStream>> Pixels) {
    public IO<int> Pages { get; init; } = IO.pure(1);

    [Description("What a standard display shows of a file whose gain map reaches further")]
    public Option<IO<PixelStream>> Standard { get; init; }

    [Description("This picture as another kind of file, by the extension of its name. Losses of that file says what it cannot keep")]
    public IO<ImageFile> Converted(string path, OutputDepth depth, ImageReading? reading = null)
        => from pixels in Pixels(reading ?? new())
           from file in IO.lift(ImageFile.Of(pixels, path, depth))
           from standard in file is ImageFile.GainMap ? Standard.Traverse(static held => held).As() : IO.pure(Option<PixelStream>.None)
           select file is ImageFile.GainMap map ? map with { Standard = standard } : file;

    public IO<Unit> Save(string path, OutputDepth depth) => Converted(path, depth).Bind(file => file.Save(path, Metadata));
}
