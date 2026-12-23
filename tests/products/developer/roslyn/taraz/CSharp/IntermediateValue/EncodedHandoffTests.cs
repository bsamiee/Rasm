using Taraz.CSharp;
using Taraz.CSharp.Projections;
using Taraz.Rhino;
using Xunit;

namespace Taraz.Tests.CSharp.IntermediateValue;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EncodedHandoffTests : CSharpRuleTest<IntermediateValueRule> {
    private static readonly (string Path, string Content) s_roles = MetadataReferences.Table(typeof(CSharpCodeFix).Assembly, "MemberRoles.txt");
    private static readonly (string Path, string Content) s_rhinoRoles = MetadataReferences.Table(typeof(RhinoCodeFix).Assembly, "MemberRoles.Rhino.txt");

    [Fact]
    public Task OnlyLosslessBytesThatReachTheDecoderConstituteARasterHandoff()
        => new CSharpCodeFixTest<IntermediateValueRule, CSharpCodeFix> {
            TestCode = """
            using System.IO;
            using SkiaSharp;

            internal static class Handoffs {
                internal static SKImage? Direct(SKImage image) => {|#0:SKImage.FromEncodedData(image.Encode(SKEncodedImageFormat.Png, 100))|};

                internal static SKBitmap Held(SKBitmap bitmap) {
                    using SKData data = bitmap.Encode(SKEncodedImageFormat.Png, 100);
                    return {|#1:SKBitmap.Decode(data)|};
                }

                internal static Eto.Drawing.Bitmap Bridged(Eto.Drawing.Bitmap bitmap) => {|#2:new Eto.Drawing.Bitmap(bitmap.ToByteArray(Eto.Drawing.ImageFormat.Png))|};

                internal static System.Drawing.Bitmap Streamed(System.Drawing.Bitmap bitmap) {
                    using MemoryStream stream = new();
                    bitmap.Save(stream, System.Drawing.Imaging.ImageFormat.Png);
                    stream.Position = 0;
                    return {|#3:new System.Drawing.Bitmap(stream)|};
                }

                internal static SKImage? Loaded(SKImage image, Stream file) {
                    using SKData data = image.Encode(SKEncodedImageFormat.Png, 100);
                    return SKImage.FromEncodedData(file);
                }

                internal static SKImage? Selected(SKImage image, System.Func<SKData?, SKData> select)
                    => SKImage.FromEncodedData(select(image.Encode(SKEncodedImageFormat.Png, 100)));

                internal static System.Drawing.Bitmap ReadThenWrite(System.Drawing.Bitmap bitmap, Stream stream) {
                    System.Drawing.Bitmap read = new(stream);
                    bitmap.Save(stream, System.Drawing.Imaging.ImageFormat.Png);
                    return read;
                }

                internal static System.Drawing.Bitmap ReadDifferentStream(System.Drawing.Bitmap bitmap, Stream stream, Stream replacement) {
                    bitmap.Save(stream, System.Drawing.Imaging.ImageFormat.Png);
                    stream = replacement;
                    return new System.Drawing.Bitmap(stream);
                }

                internal static System.Drawing.Bitmap ReadReplacedContents(System.Drawing.Bitmap bitmap, byte[] file) {
                    using MemoryStream stream = new();
                    bitmap.Save(stream, System.Drawing.Imaging.ImageFormat.Png);
                    stream.SetLength(0);
                    stream.Write(file);
                    stream.Position = 0;
                    return new System.Drawing.Bitmap(stream);
                }

                internal static System.Drawing.Bitmap UnknownReplacement(System.Drawing.Bitmap bitmap, byte[] file) {
                    using MemoryStream stream = new();
                    bitmap.Save(stream, System.Drawing.Imaging.ImageFormat.Png);
                    stream.Position = 0;
                    stream.Write(file);
                    stream.Position = 0;
                    return new System.Drawing.Bitmap(stream);
                }

                internal static System.Drawing.Bitmap ConditionalReplacement(System.Drawing.Bitmap bitmap, byte[] file, bool replace) {
                    using MemoryStream stream = new();
                    bitmap.Save(stream, System.Drawing.Imaging.ImageFormat.Png);
                    if (replace) {
                        stream.SetLength(0);
                        stream.Write(file);
                    }
                    stream.Position = 0;
                    return {|#6:new System.Drawing.Bitmap(stream)|};
                }

                internal static System.Drawing.Bitmap ReadAlias(System.Drawing.Bitmap bitmap) {
                    using MemoryStream stream = new();
                    Stream alias = stream;
                    bitmap.Save(alias, System.Drawing.Imaging.ImageFormat.Png);
                    stream.Position = 0;
                    return {|#4:new System.Drawing.Bitmap(stream)|};
                }

                internal static SKImage? ReadArray(SKImage image) {
                    using SKData? data = image.Encode(SKEncodedImageFormat.Png, 100);
                    return {|#5:SKImage.FromEncodedData(data!.ToArray())|};
                }

                internal static SKBitmap Lossy(SKBitmap bitmap) => SKBitmap.Decode(bitmap.Encode(SKEncodedImageFormat.Jpeg, 1));

                internal static SKImage? RetainedEncoding(SKImage image) => SKImage.FromEncodedData(image.Encode());

                internal static SKBitmap Configured(SKPixmap pixmap, SKPngEncoderOptions options)
                    => {|#7:SKBitmap.Decode(pixmap.Encode(options))|};

                internal static System.Drawing.Bitmap ReencodedAsJpeg(System.Drawing.Bitmap bitmap) {
                    using MemoryStream stream = new();
                    bitmap.Save(stream, System.Drawing.Imaging.ImageFormat.Png);
                    stream.Position = 0;
                    bitmap.Save(stream, System.Drawing.Imaging.ImageFormat.Jpeg);
                    stream.Position = 0;
                    return new System.Drawing.Bitmap(stream);
                }
            }
            """,
            TestState = { AdditionalFiles = { s_roles, s_rhinoRoles } },
            ExpectedDiagnostics = {
                Diagnostic("TNET0209").WithLocation(0).WithArguments("SKImage.Encode", "copy the pixels between the rasters in place of `SKImage.FromEncodedData`"),
                Diagnostic("TNET0209").WithLocation(1).WithArguments("SKBitmap.Encode", "copy the pixels between the rasters in place of `SKBitmap.Decode`"),
                Diagnostic("TNET0209").WithLocation(2).WithArguments("Bitmap.ToByteArray", "copy the pixels between the rasters in place of `new Bitmap`"),
                Diagnostic("TNET0209").WithLocation(3).WithArguments("Image.Save", "copy the pixels between the rasters in place of `new Bitmap`"),
                Diagnostic("TNET0209").WithLocation(4).WithArguments("Image.Save", "copy the pixels between the rasters in place of `new Bitmap`"),
                Diagnostic("TNET0209").WithLocation(5).WithArguments("SKImage.Encode", "copy the pixels between the rasters in place of `SKImage.FromEncodedData`"),
                Diagnostic("TNET0209").WithLocation(6).WithArguments("Image.Save", "copy the pixels between the rasters in place of `new Bitmap`"),
                Diagnostic("TNET0209").WithLocation(7).WithArguments("SKPixmap.Encode", "copy the pixels between the rasters in place of `SKBitmap.Decode`"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task CopyingIntoThePngStreamReplacesItsContentsButCopyingOutLeavesThemIntact()
        => new CSharpCodeFixTest<IntermediateValueRule, CSharpCodeFix> {
            TestCode = """
        using System.Drawing;
        using System.Drawing.Imaging;
        using System.IO;
        using System.Threading.Tasks;

        internal static class Images {
            internal static async Task<Bitmap> Replaced(Bitmap original, Stream file, MemoryStream buffer) {
                original.Save(buffer, ImageFormat.Png);
                buffer.SetLength(0);
                await file.CopyToAsync(buffer);
                buffer.Position = 0;
                return new Bitmap(buffer);
            }

            internal static Bitmap Saved(Bitmap original, Stream file, MemoryStream buffer) {
                original.Save(buffer, ImageFormat.Png);
                buffer.Position = 0;
                buffer.CopyTo(file);
                buffer.Position = 0;
                return {|TNET0209:new Bitmap(buffer)|};
            }
        }
        """,
            TestState = { AdditionalFiles = { s_roles } },
        }.RunAsync(TestContext.Current.CancellationToken);
}
