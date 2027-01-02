using System.Drawing;
using CsCheck;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Geometry;
using Rhino.UI;
using Xunit;

namespace Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ExtrusionTests {
    private const double Grid = 0.001;

    private static readonly Gen<double> s_length = Gen.Int[2, 100_000].Select(static units => units * Grid);

    private static Brep Prism(double width, double depth, double height) {
        using NurbsCurve outline = new Rectangle3d(Plane.WorldXY, width, depth).ToNurbsCurve();
        using Extrusion? extrusion = Extrusion.Create(outline, height, cap: true);
        Assert.NotNull(extrusion);
        Brep? prism = extrusion.ToBrep(splitKinkyFaces: true);
        Assert.NotNull(prism);
        return prism;
    }

    // --- [GEOMETRY]

    [Fact]
    public void CappedRectangleEnclosesItsAreaTimesHeight() => s_length.Select(s_length, s_length).Sample(AssertSolid);

    [Fact]
    public void SmallestGridPrismKeepsItsVolume() => AssertSolid(2 * Grid, 2 * Grid, 2 * Grid);

    [Fact]
    public void OpenProfileCannotBeCapped() {
        using LineCurve outline = new(Point3d.Origin, new Point3d(1, 0, 0));
        using Extrusion? extrusion = Extrusion.Create(outline, Plane.WorldXY, 1, cap: true);
        Assert.NotNull(extrusion);
        Assert.False(extrusion.IsSolid);
        Assert.Equal(0, extrusion.CapCount);
    }

    private static void AssertSolid(double width, double depth, double height) {
        using Brep prism = Prism(width, depth, height);
        Assert.True(prism.IsValidWithLog(out string log), log);
        Assert.True(prism.IsSolid);
        double volume = width * depth * height;
        Assert.Equal(volume, prism.GetVolume(), volume * RhinoMath.SqrtEpsilon);
    }

    // --- [DOCUMENTS]

    [Fact]
    public async Task ExtrusionsShareOneUndoRecordAndSurviveSave() {
        DirectoryInfo folder = Directory.CreateTempSubdirectory();
        string file = Path.Combine(folder.FullName, "extrusions.3dm");
        try {
            await RhinoTestHost.OnMainThreadAsync(() => {
                using RhinoDoc doc = RhinoDoc.CreateHeadless(file3dmTemplatePath: null);
                using TextLog audit = new();
                using FileWriteOptions options = new() { SuppressDialogBoxes = true };
                using Brep first = Prism(2, 1, 0.3);
                using Brep second = first.DuplicateBrep();
                Assert.True(second.Translate(Vector3d.ZAxis));
                doc.UndoRecordingEnabled = true;
                uint record = doc.BeginUndoRecord("Add extrusions");
                try {
                    Assert.NotEqual(0u, record);
                    using Layer layer = new() { Name = nameof(Extrusion) };
                    using ObjectAttributes attributes = new() { LayerIndex = doc.Layers.Add(layer) };
                    Assert.True(attributes.LayerIndex >= 0);
                    Assert.NotEqual(Guid.Empty, doc.Objects.AddBrep(first, attributes));
                    Assert.NotEqual(Guid.Empty, doc.Objects.AddBrep(second, attributes));
                } finally {
                    Assert.True(doc.EndUndoRecord(record));
                }

                Assert.True(doc.Audit(audit, attemptRepair: false), audit.ToString());
                Assert.Equal(record, Assert.Single(doc.GetUndoRecords()).SerialNumber);
                Assert.True(doc.Write3dmFile(file, options));
                Assert.True(doc.Undo());
                Assert.Equal(0, doc.Objects.ObjectCount(new ObjectEnumeratorSettings()));
                Assert.Null(doc.Layers.FindName(nameof(Extrusion)));
            });
            using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(file));
            Layer layer = Assert.Single(saved.AllLayers, static layer => layer.Name is nameof(Extrusion));
            void AssertPlaced(File3dmObject item) {
                Assert.True(Assert.IsType<Brep>(item.Geometry).IsSolid);
                Assert.Equal(layer.Index, item.Attributes.LayerIndex);
            }

            Assert.Collection(saved.Objects, AssertPlaced, AssertPlaced);
        } finally {
            folder.Delete(recursive: true);
        }
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ExtrusionChangesTheViewItIsDrawnIn() {
        (byte[] empty, byte[] drawn) = await RhinoTestHost.OnMainThreadAsync(static () => RhinoProcess.Viewed(static doc => {
            using Brep prism = Prism(4, 2, 1);
            RhinoView view = Assert.IsType<RhinoView>(doc.Views.ActiveView, exactMatch: false);
            Assert.True(view.ActiveViewport.ZoomBoundingBox(prism.GetBoundingBox(accurate: true)));
            byte[] before = Captured(view);
            Assert.NotEqual(Guid.Empty, doc.Objects.AddBrep(prism));
            return (before, Captured(view));
        }));
        Assert.NotEqual(empty, drawn);
    }

    private static byte[] Captured(RhinoView view) {
        view.Redraw();
        using Bitmap capture = view.CaptureToBitmap() ?? throw new InvalidOperationException("Rhino could not capture the view.");
        using Eto.Drawing.Bitmap image = capture.ToEto();
        return image.ToByteArray(Eto.Drawing.ImageFormat.Png);
    }
}
