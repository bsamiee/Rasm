using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PointCells(
    simulation_neighbor_grid Grid,
    KernelRows Starts,
    KernelRows Order) {
    public static unsafe Fin<PointCells> Of(KernelRows points, SimulationDomain box, UnitsNet.Length reach, Option<KernelRows> count = default) {
        float side = (float)reach.Meters;
        Seq<double> cells = Seq(box.Size.X, box.Size.Y, box.Size.Z).Map(length => double.Max(1d, double.Ceiling(length / side))).Strict();
        double held = cells.Fold(1d, static (product, along) => product * along);
        return from sized in Fault.Unless(side > 0f && held < int.MaxValue, ImagingReason.Range, (box.Size, reach))
               from placed in Fault.Unless(points.Count > 0 && points.Stride >= 3 * sizeof(float) && points.Stride % sizeof(float) is 0, ImagingReason.Mismatch, (points.Count, points.Stride))
               let grid = new simulation_neighbor_grid { lower = box.Origin, reach = side, cells = cells.Map(static along => (uint)along).ToArray(), stride = (uint)(points.Stride / sizeof(float)) }
               let run = new KernelRun(new KernelPlan(typeof(PointCells).Assembly, SimulationNative.Export(nameof(SimulationPlans.simulation_neighbors_plan)), PixelExtent.Single,
                   () => PlannedOperation.Pinned(pins => (nint)pins.Of<simulation_neighbors>(new simulation_neighbors { grid = grid, capacity = (uint)points.Count }))) {
                   ShaderResource = SimulationLibrary.ShaderResource,
                   Reads = [((uint)simulation_neighbors_role.points, points), .. count.Map(static rows => ((uint)simulation_neighbors_role.count, (KernelResource)rows)).ToSeq()],
                   Writes = [(uint)simulation_neighbors_role.starts, (uint)simulation_neighbors_role.order],
               }, KernelOutput.Rows.Of<uint>((int)held + 1), new KernelOutput.Rows(points.Count, 2 * sizeof(uint)))
               select new PointCells(grid, run.Rows(0), run.Rows(1));
    }
}
