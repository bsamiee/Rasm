using System.Buffers.Binary;
using System.Numerics;
using System.Text;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Testing;
using TinyEXR;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LutFormatTests : IDisposable {
    private static readonly FileMetadata s_metadata = new("Rasm.Imaging.Tests", DateTimeOffset.UnixEpoch, 72, Empty);

    // --- [CUBE_AND_SPI]

    [Fact]
    public async Task CubeRoundTrips1D3DAndShapedTransformAndRejectsMissingHeaders() {
        Lut1D shaper = Lut1D.From((float[])[0f, 0f, 0f, 0.3f, 0.4f, 0.5f, 1f, 1f, 1f], new(-0.5f), new(1.5f)).ThrowIfFail();
        Lut3D cube = Lut3D.From(2, SampleCube(2), Vector3.Zero, Vector3.One).ThrowIfFail();
        ColorTransform shaped = ColorTransform.Of([new ColorTransform.ChannelCurve(shaper), new ColorTransform.Cube(cube, LutInterpolation.Tetrahedral)]);

        byte[] encoded = await EncodeAsync(LutFormat.Cube, shaped, "shaped");
        ColorTransform decoded = LutFormat.Cube.Decode(encoded).ThrowIfFail();
        Assert.Equal(2, decoded.Steps.Count);
        Lut1D decodedShaper = Assert.IsType<ColorTransform.ChannelCurve>(decoded.Steps[0]).Table;
        Assert.Equal(shaper.DomainMinimum, decodedShaper.DomainMinimum);
        Assert.Equal(shaper.DomainMaximum, decodedShaper.DomainMaximum);
        AssertSpanClose(shaper.Data, decodedShaper.Data, 1e-5f);
        AssertSpanClose(cube.Data, Assert.IsType<ColorTransform.Cube>(decoded.Steps[1]).Lattice.Data, 1e-5f);

        _ = Expect.FailedReason(LutFormat.Cube.Decode("0 0 0\n1 1 1\n"u8.ToArray()), ImagingReason.Missing);
        _ = Expect.FailedReason(LutFormat.Cube.Decode("LUT_1D_SIZE 3\n0 0 0\n1 1 1\n"u8.ToArray()), ImagingReason.Miscounted);
    }

    [Fact]
    public async Task SpiFormatsRoundTrip1D3DAndMatrixIncludingTwoComponentSpi1d() {
        Lut1D mono = Lut1D.From((float[])[0f, 0f, 0f, 0.6f, 0.6f, 0.6f, 1f, 1f, 1f], new(-0.25f), new(1.25f)).ThrowIfFail();
        ColorTransform decodedMono = LutFormat.Spi1d.Decode(await EncodeAsync(LutFormat.Spi1d, new ColorTransform.ChannelCurve(mono), "mono")).ThrowIfFail();
        AssertSpanClose(mono.Data, Assert.IsType<ColorTransform.ChannelCurve>(decodedMono).Table.Data, 1e-5f);

        ColorTransform twoChannel = LutFormat.Spi1d.Decode("Version 1\nFrom 0 1\nLength 2\nComponents 2\n{\n0.1 0.2\n0.8 0.9\n}\n"u8.ToArray()).ThrowIfFail();
        AssertSpanClose([0.1f, 0.2f, 0f, 0.8f, 0.9f, 0f], Assert.IsType<ColorTransform.ChannelCurve>(twoChannel).Table.Data, 1e-6f);

        Lut3D cube = Lut3D.From(2, SampleCube(2), Vector3.Zero, Vector3.One).ThrowIfFail();
        ColorTransform decodedCube = LutFormat.Spi3d.Decode(await EncodeAsync(LutFormat.Spi3d, new ColorTransform.Cube(cube, LutInterpolation.Tetrahedral), "spi3d")).ThrowIfFail();
        AssertSpanClose(cube.Data, Assert.IsType<ColorTransform.Cube>(decodedCube).Lattice.Data, 1e-5f);

        ColorTransform.Affine affine = new(new Matrix4x4(1.1f, 0.05f, -0.02f, 0f, -0.03f, 0.95f, 0.04f, 0f, 0.01f, -0.02f, 1.08f, 0f, 0.01f, -0.02f, 0.03f, 1f));
        ColorTransform decodedMatrix = LutFormat.SpiMatrix.Decode(await EncodeAsync(LutFormat.SpiMatrix, affine, "mtx")).ThrowIfFail();
        Matrix4x4 actual = Assert.IsType<ColorTransform.Affine>(decodedMatrix).Matrix;
        Assert.Equal(affine.Matrix.M11, actual.M11, 1e-5f);
        Assert.Equal(affine.Matrix.Translation.X, actual.Translation.X, 1e-5f);
        Assert.Equal(affine.Matrix.Translation.Z, actual.Translation.Z, 1e-5f);
    }

    // --- [3DL_CSP_CDL]

    [Fact]
    public async Task Autodesk3dlCineSpaceAndAscCdlFormatsRoundTrip() {
        Lut3D cube4 = Lut3D.From(4, SampleCube(4), Vector3.Zero, Vector3.One).ThrowIfFail();
        ColorTransform decoded3dl = LutFormat.Autodesk.Decode(await EncodeAsync(LutFormat.Autodesk, new ColorTransform.Cube(cube4, LutInterpolation.Tetrahedral), "mesh")).ThrowIfFail();
        AssertSpanClose(cube4.Data, Assert.IsType<ColorTransform.Cube>(decoded3dl).Lattice.Data, 1e-3f);

        Lut1D shaper = Lut1D.From((float[])[0f, 0f, 0f, 0.2f, 0.35f, 0.5f, 0.7f, 0.8f, 0.9f, 1f, 1f, 1f], new(-0.1f), new(1.2f)).ThrowIfFail();
        ColorTransform cspInput = ColorTransform.Of([new ColorTransform.ChannelCurve(shaper), new ColorTransform.Cube(Lut3D.From(2, SampleCube(2), Vector3.Zero, Vector3.One).ThrowIfFail(), LutInterpolation.Tetrahedral)]);
        ColorTransform decodedCsp = LutFormat.CineSpace.Decode(await EncodeAsync(LutFormat.CineSpace, cspInput, "csp-meta")).ThrowIfFail();
        Assert.Equal(2, decodedCsp.Steps.Count);
        Assert.Equal(65536, Assert.IsType<ColorTransform.ChannelCurve>(decodedCsp.Steps[0]).Table.Length);
        AssertSpanClose(SampleCube(2), Assert.IsType<ColorTransform.Cube>(decodedCsp.Steps[1]).Lattice.Data, 1e-5f);

        ColorTransform.Cdl cdl = new(CdlStyle.FwdNoClamp, new(1.1f, 0.95f, 1.05f), new(0.02f, -0.01f, 0.03f), new(1.2f, 1.0f, 0.9f), 0.9f);
        await Assert.AllAsync([LutFormat.ColorCorrection, LutFormat.ColorCorrectionCollection, LutFormat.ColorDecisionList], async format =>
            Assert.Equal(cdl, Assert.IsType<ColorTransform.Cdl>(format.Decode(await EncodeAsync(format, cdl, "grade")).ThrowIfFail())));
    }

    // --- [IMAGE_AND_DDS_LUTS]

    [Fact]
    public async Task HaldKeyShotDdsAndFileReaderDecodeOrRejectAccurately() {
        Lut3D cube4 = Lut3D.From(4, SampleCube(4), Vector3.Zero, Vector3.One).ThrowIfFail();
        await Assert.AllAsync([LutFormat.Hald, LutFormat.KeyShotLookup], async format => {
            ColorTransform decoded = format.Decode(await EncodeAsync(format, new ColorTransform.Cube(cube4, LutInterpolation.Tetrahedral), format.Key)).ThrowIfFail();
            AssertSpanClose(cube4.Data, Assert.IsType<ColorTransform.Cube>(decoded).Lattice.Data, 2e-4f);
        });

        byte[] dds = BuildRgb9E5Dds(2, [new(0f, 0f, 0f), new(1f, 0f, 0f), new(0f, 1f, 0f), new(1f, 1f, 0f), new(0f, 0f, 1f), new(1f, 0f, 1f), new(0f, 1f, 1f), new(1f, 1f, 1f)]);
        ColorTransform decodedDds = LutFormat.DirectDrawSurface.Decode(dds).ThrowIfFail();
        AssertSpanClose([.. Enumerable.Range(0, 8).SelectMany(static i => new[] { i % 2, i / 2 % 2, i / 4 }).Select(static axis => (float)axis)], Assert.IsType<ColorTransform.Cube>(decodedDds).Lattice.Data, 1e-3f);
        _ = Expect.FailedReason(LutFormat.DirectDrawSurface.Decode(dds.AsMemory(0, 100)), ImagingReason.Unsupported);
        ColorTransform reread = LutFormat.DirectDrawSurface.Decode(await EncodeAsync(LutFormat.DirectDrawSurface, decodedDds, "dds")).ThrowIfFail();
        AssertSpanClose(Assert.IsType<ColorTransform.Cube>(decodedDds).Lattice.Data, Assert.IsType<ColorTransform.Cube>(reread).Lattice.Data, 1e-6f);
        Lut3D negative = Lut3D.From(2, Enumerable.Repeat(-1f, 24).ToArray(), Vector3.Zero, Vector3.One).ThrowIfFail();
        _ = Expect.FailedReason(LutFormat.DirectDrawSurface.Encode(new ColorTransform.Cube(negative, LutInterpolation.Tetrahedral), "dds", s_metadata), ImagingReason.Unsupported);

        string cubePath = Path.Combine(_folder.FullName, "sample.cube");
        await File.WriteAllBytesAsync(cubePath, await EncodeAsync(LutFormat.Cube, new ColorTransform.Cube(cube4, LutInterpolation.Tetrahedral), "file"), TestContext.Current.CancellationToken);
        Assert.IsType<ColorTransform.Cube>(await LutFormat.Read(cubePath).RunAsync(TestContext.Current.CancellationToken));

        string unknownPath = Path.Combine(_folder.FullName, "sample.unknown");
        await File.WriteAllTextAsync(unknownPath, "data", TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(LutFormat.Read(unknownPath), ImagingReason.UnknownFormat);
        _ = await Expect.FailReasonAsync(LutFormat.Read(Path.Combine(_folder.FullName, "missing.cube")), ImagingReason.Unreadable);
    }

    // --- [FIXTURES]

    private readonly DirectoryInfo _folder = Directory.CreateTempSubdirectory();

    public void Dispose() => _folder.Delete(recursive: true);

    private static async Task<byte[]> EncodeAsync(LutFormat format, ColorTransform transform, string name) {
        await using MemoryStream stream = new();
        await format.Encode(transform, name, s_metadata).ThrowIfFail()(stream).RunAsync(TestContext.Current.CancellationToken);
        return stream.ToArray();
    }

    private static float[] SampleCube(int edge)
        => [.. Enumerable.Range(0, edge * edge * edge).SelectMany(i => {
            float r = i % edge / (float)(edge - 1);
            float g = i / edge % edge / (float)(edge - 1);
            float b = i / (edge * edge) / (float)(edge - 1);
            return new[] { r * 0.8f + g * 0.1f, g * 0.9f + b * 0.05f, b * 0.85f + r * 0.05f };
        })];

    private static byte[] BuildRgb9E5Dds(int edge, ReadOnlySpan<Vector3> voxels) {
        byte[] buffer = new byte[148 + 4 * voxels.Length];
        Encoding.ASCII.GetBytes("DDS ").CopyTo(buffer, 0);
        BinaryPrimitives.WriteInt32LittleEndian(buffer.AsSpan(12), edge);
        BinaryPrimitives.WriteInt32LittleEndian(buffer.AsSpan(16), edge);
        BinaryPrimitives.WriteInt32LittleEndian(buffer.AsSpan(24), edge);
        Encoding.ASCII.GetBytes("DX10").CopyTo(buffer, 84);
        BinaryPrimitives.WriteUInt32LittleEndian(buffer.AsSpan(128), 67u);
        for (int index = 0; index < voxels.Length; index++) {
            Vector3 v = voxels[index];
            const uint Exponent = 16u;
            uint r = (uint)float.Clamp(v.X * 256f, 0f, 511f);
            uint g = (uint)float.Clamp(v.Y * 256f, 0f, 511f);
            uint b = (uint)float.Clamp(v.Z * 256f, 0f, 511f);
            BinaryPrimitives.WriteUInt32LittleEndian(buffer.AsSpan(148 + 4 * index), r | (g << 9) | (b << 18) | (Exponent << 27));
        }

        return buffer;
    }

    private static void AssertSpanClose(ReadOnlySpan<float> expected, ReadOnlySpan<float> actual, float tolerance) {
        Assert.Equal(expected.Length, actual.Length);
        Assert.All(expected.ToArray().Zip(actual.ToArray()), pair => Assert.Equal(pair.First, pair.Second, tolerance));
    }
}
