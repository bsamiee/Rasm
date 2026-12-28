using System.ComponentModel;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Points sorted into the cells of a box, so a kernel of the caller's own finds those near a place without reading them all. One run makes both lists, for as many kernels as read them")]
public sealed record PointCells(
    [property: Description("Cells as Neighbor_cells takes them in a shader")] simulation_neighbor_grid Grid,
    [property: Description("Place of the first point of each cell in the order, a uint, and one more that ends the last cell")] KernelRows Starts,
    [property: Description("Two uints for each point: its cell and its number. Those of one cell stand in the order of the points")] KernelRows Order) {
    [Description("Sorts rows that each start with a place of three floats in meters, as those of living particles do. No two neighbors lie farther apart than the reach. Points outside the box join its nearest cell, and those without a finite place follow the last")]
    public static Fin<PointCells> Of(KernelRows points, SimulationDomain box, UnitsNet.Length reach, Option<KernelRows> count = default) {
        float side = (float)reach.Meters;
        Seq<double> cells = Seq(box.Size.X, box.Size.Y, box.Size.Z).Map(length => double.Max(1d, double.Ceiling(length / side))).Strict();
        double held = cells.Fold(1d, static (product, along) => product * along);
        return from sized in Fault.Unless(side > 0f && held < int.MaxValue, ImagingReason.Range, (box.Size, reach))
               from placed in Fault.Unless(points.Count > 0 && points.Stride >= 3 * sizeof(float) && points.Stride % sizeof(float) is 0, ImagingReason.Mismatch, (points.Count, points.Stride))
               from one in PixelExtent.Validated(1, 1)
               let grid = new simulation_neighbor_grid { lower = box.Origin, reach = side, cells = cells.Map(static along => (uint)along).ToArray(), stride = (uint)(points.Stride / sizeof(float)) }
               let run = new KernelRun(new KernelPlan(typeof(PointCells).Assembly, BundledNativeLibrary.Export(nameof(Planners.simulation_neighbors_plan)), one, () => Stated(grid, points.Count)) {
                   Reads = [((uint)simulation_neighbors_role.points, points), .. count.Map(static rows => ((uint)simulation_neighbors_role.count, (KernelResource)rows)).ToSeq()],
                   Writes = [(uint)simulation_neighbors_role.starts, (uint)simulation_neighbors_role.order],
               }, KernelOutput.Rows.Of<uint>((int)held + 1), new KernelOutput.Rows(points.Count, 2 * sizeof(uint)))
               select new PointCells(grid, run.Rows(0), run.Rows(1));
    }

    private static unsafe (nint Address, IDisposable Owner) Stated(simulation_neighbor_grid grid, int capacity) {
        PinnedMemory pins = new();
        return ((nint)pins.Of<simulation_neighbors>(new[] { new simulation_neighbors { grid = grid, capacity = (uint)capacity } }), pins);
    }
}
