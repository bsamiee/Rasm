using System.Drawing;
using System.Drawing.Imaging;
using CsCheck;
using Library;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Geometry;
using Xunit;

namespace Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SlabTests {
    private const double Tolerance = 0.001;

    private static readonly Gen<double> Length = Gen.Int[2, 100_000].Select(static units => units * Tolerance);

    private static Brep Slab(double width, double depth, double height) {
        using NurbsCurve outline = new Rectangle3d(Plane.WorldXY, width, depth).ToNurbsCurve();
        return Assert.IsType<Brep>(Slabs.Extrude(outline, height, Tolerance));
    }

    [Fact]
    public void ExtrudedSlabIsValidSolidWithExactVolume() => Gen.Select(Length, Length, Length).Sample(AssertSolid);

    [Fact]
    public void SmallestGridSlabKeepsItsVolume() => AssertSolid(2 * Tolerance, 2 * Tolerance, 2 * Tolerance);

    [Fact]
    public void OpenOutlineHasNoSlab() {
        using LineCurve outline = new(Point3d.Origin, new Point3d(1, 0, 0));
        Assert.Null(Slabs.Extrude(outline, 1, Tolerance));
    }

    private static void AssertSolid(double width, double depth, double height) {
        using Brep slab = Slab(width, depth, height);
        Assert.True(slab.IsValidWithLog(out string log), log);
        Assert.True(slab.IsSolid);
        Assert.Equal(width * depth * height, slab.GetVolume(Tolerance, Tolerance), Tolerance * ((width * depth) + (height * (width + depth))));
    }

    [Fact]
    public async Task PlacedSlabsShareOneUndoRecordAndSurviveSave() {
        DirectoryInfo folder = Directory.CreateTempSubdirectory();
        string file = Path.Combine(folder.FullName, "slabs.3dm");
        try {
            var placed = await RhinoTestHost.OnMainThread(() => {
                using RhinoDoc doc = RhinoDoc.CreateHeadless(null);
                using TextLog audit = new();
                using FileWriteOptions options = new() { SuppressDialogBoxes = true };
                using Brep first = Slab(2, 1, 0.3);
                using Brep second = Slab(2, 1, 0.3);
                return (
                    ids: Slabs.Place(doc, [first, second], "Slabs"),
                    valid: doc.Audit(audit, attemptRepair: false),
                    log: audit.ToString(),
                    undo: doc.GetUndoRecords().Select(static record => record.Description).ToArray(),
                    written: doc.Write3dmFile(file, options),
                    undone: doc.Undo(),
                    remaining: doc.Objects.ObjectCount(new ObjectEnumeratorSettings()));
            });
            Assert.DoesNotContain(Guid.Empty, placed.ids);
            Assert.True(placed.valid, placed.log);
            Assert.Equal(["Place Slabs"], placed.undo);
            Assert.True(placed.undone);
            Assert.Equal(0, placed.remaining);
            Assert.True(placed.written);
            using File3dm saved = File3dm.Read(file);
            Assert.Contains("Slabs", saved.AllLayers.Select(static layer => layer.Name));
            Assert.Equal(2, saved.Objects.Count(static item => item.Geometry is Brep { IsSolid: true }));
        } finally {
            folder.Delete(recursive: true);
        }
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task PlacedSlabChangesTheViewItIsDrawnIn() {
        var (empty, drawn) = await RhinoTestHost.OnMainThread(static () => RhinoProcess.Viewed(static doc => {
            using Brep slab = Slab(4, 2, 1);
            RhinoView view = doc.Views.Add(nameof(PlacedSlabChangesTheViewItIsDrawnIn), DefinedViewportProjection.Perspective, new Rectangle(0, 0, 600, 400), floating: true);
            view.ActiveViewport.ZoomBoundingBox(slab.GetBoundingBox(accurate: true));
            byte[] before = Captured(view);
            Slabs.Place(doc, [slab], "Slabs");
            return (before, Captured(view));
        }));
        Assert.NotEqual(empty, drawn);
    }

    private static byte[] Captured(RhinoView view) {
        view.Redraw();
        using Bitmap capture = view.CaptureToBitmap();
        using MemoryStream image = new();
        capture.Save(image, ImageFormat.Png);
        return image.ToArray();
    }
}
