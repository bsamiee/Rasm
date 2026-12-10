using System.Globalization;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Rhino.Persistence;
using Rhino.Collections;

namespace Rasm.Rhino.Benchmarks.Apps;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ArchDragSnapshot(double Span, double Rise, double Thickness, int Segments);

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rhino", "Apps")]
public class ProductWorkflowBenchmarks {

    // --- [FIXTURES]

    private static readonly DictionaryCodec<ArchDragSnapshot> s_snapshotCodec = ArchivableDictionaries.Json<ArchDragSnapshot>(nameof(ArchDragSnapshot), version: 1);

    [GlobalSetup]
    public void VerifyOracles() {
        double easyArch = ArchesParametricDragWorkflow(ticks: 10);
        double hardArch = ArchesParametricDragWorkflow(ticks: 100);
        DigestValidator.Require("Rhino.Apps.Arches.Sensitivity", hardArch > easyArch * 5d);

        int easyDarkroom = DarkroomChainAndSnapshotWorkflow(entries: 20);
        int hardDarkroom = DarkroomChainAndSnapshotWorkflow(entries: 200);
        DigestValidator.Require("Rhino.Apps.Darkroom.Sensitivity", hardDarkroom > easyDarkroom * 5);
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(10)]
    [Arguments(100)]
    public double ArchesParametricDragWorkflow(int ticks) =>
        RhinoBenchHost.WithHeadlessDocument(doc => {
            double totalLength = 0d;
            Guid currentId = Guid.Empty;
            for (int tick = 0; tick < ticks; tick++) {
                double span = 4.0d + (tick * 0.05d);
                double rise = span * (0.55d + (tick % 10 * 0.025d));
                using PolyCurve intrados = BuildPointedArchCurve(span, rise);
                totalLength += intrados.GetLength();
                currentId = currentId == Guid.Empty
                    ? doc.Objects.AddCurve(intrados)
                    : doc.Objects.Replace(currentId, intrados) ? currentId : Guid.Empty;
                DigestValidator.Require("Rhino.Apps.Arches.ObjectValid", currentId != Guid.Empty);
            }
            _ = DisplayBenchHarness.RequireCleanAudit(doc, "after ArchesParametricDragWorkflow");
            return totalLength;
        });

    [Benchmark]
    [Arguments(20)]
    [Arguments(200)]
    public int DarkroomChainAndSnapshotWorkflow(int entries) {
        int stepsVerified = 0;
        for (int index = 0; index < entries; index++) {
            PixelPass.Point pass = BuildDarkroomPostChain(exposure: 0.25f + (index * 0.01f), bloomLevels: 4);
            ArchDragSnapshot snapshot = new(Span: 6d + (index * 0.1d), Rise: 4.2d, Thickness: 0.45d, Segments: 16);
            ArchivableDictionary encoded = s_snapshotCodec.ToDictionary(snapshot).ThrowIfFail();
            StoredRecord<ArchDragSnapshot> decoded = s_snapshotCodec.FromDictionary(encoded).ThrowIfFail();
            ArchDragSnapshot value = decoded.Present.ToFin(Error.New("Decoded Darkroom snapshot absent.")).ThrowIfFail();
            DigestValidator.RequireEqual(string.Create(CultureInfo.InvariantCulture, $"Darkroom.Snapshot.{index}"), snapshot.Segments, value.Segments);
            if (pass.Input is PixelPass.Filtered)
                stepsVerified++;
        }
        return stepsVerified;
    }

    // --- [GENERATORS]

    private static PolyCurve BuildPointedArchCurve(double span, double rise) {
        double halfSpan = span * 0.5d;
        double radius = ((halfSpan * halfSpan) + (rise * rise)) / (2d * halfSpan);
        Point3d leftSpring = new(-halfSpan, 0d, 0d);
        Point3d rightSpring = new(halfSpan, 0d, 0d);
        Point3d crown = new(0d, rise, 0d);
        double leftMidX = -halfSpan + (radius * (1d - double.Cos(double.Asin(rise / radius) * 0.5d)));
        double leftMidY = radius * double.Sin(double.Asin(rise / radius) * 0.5d);
        Arc leftArc = new(leftSpring, new Point3d(leftMidX, leftMidY, 0d), crown);
        Arc rightArc = new(crown, new Point3d(-leftMidX, leftMidY, 0d), rightSpring);
        PolyCurve curve = new();
        _ = curve.Append(leftArc);
        _ = curve.Append(rightArc);
        return curve;
    }

    private static PixelPass.Point BuildDarkroomPostChain(float exposure, int bloomLevels) {
        PixelPass graded = new PixelPass.Point(
            new PixelPass.Frame(),
            ColorTransform.Of([
                new ColorTransform.Affine(Matrix4x4.CreateScale(float.Exp2(exposure))),
                new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(1.04f, 1.0f, 0.98f), Vector3.Zero, new(1.02f), 1.05f),
            ]));
        PixelPass optics = new PixelPass.Filtered(graded, new ImageFilter.Bloom(bloomLevels));
        return new PixelPass.Point(optics, ColorTransform.Of([new ColorTransform.PbrNeutral(), Transfer.Gamma.Srgb.Encode]));
    }
}
