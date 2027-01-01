using System.Numerics;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Simulation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Growth {
    public static Fin<Seq<(Vector3 Position, float Radius, uint Parent)>> Tree(UnitsNet.Length height, UnitsNet.Length crown, UnitsNet.Length stem, UnitsNet.Length clearStem, int seed) {
        float width = (float)crown.Meters;
        float baseHeight = (float)clearStem.Meters;
        float rise = (float)(height - clearStem).Meters;
        float radius = (float)stem.Meters / 2f;
        return baseHeight >= 0f && radius > 0f && rise > 0f && width > 0f
            ? SimulationLibrary.Interface.Run(() => Branches(width, baseHeight, rise, radius, seed))
            : Fault.Of(ImagingReason.Range, (height, crown, stem, clearStem));
    }

    private static unsafe Fin<Seq<(Vector3 Position, float Radius, uint Parent)>> Branches(float width, float baseHeight, float rise, float radius, int seed) {
        simulation_branch_parameters form = SimulationNative.simulation_branch_parameters_tree;
        float scale = float.Max(width, rise) / form.leader;
        simulation_branch_parameters tree = form with {
            spacing = form.spacing * scale,
            reach = form.reach * scale,
            clearance = form.clearance * scale,
            persistence = form.persistence * scale,
            step = float.Min(form.step * scale, float.Min(width, rise)),
            leader = rise,
            seed = form.seed with { seed = seed },
            pull = Vector3.UnitZ * form.pull.Length(),
            girth = form.girth with { tip = form.girth.tip * (radius / form.girth.widest), widest = radius },
        };
        Vector3 foot = Vector3.UnitZ * baseHeight;
        simulation_growth_tip tip = new() { position = foot, heading = Vector3.UnitZ };
        simulation_growth_scene scene = new() {
            domain = SimulationDomain.Outdoors(foot - new Vector3(width, width, 0f) / 2f, new Vector3(width, width, float.BitIncrement(rise))).Record,
            tips = &tip, tip_count = 1,
        };
        using SpanOwner<field_branch_station> rows = SpanOwner<field_branch_station>.Allocate((int)tree.most);
        scheduling_refusal refusal = default;
        fixed (field_branch_station* stations = rows.Span) {
            nuint count = SimulationNative.simulation_branches_grow(&scene, &tree, stations, tree.most, &refusal);
            Seq<(Vector3 Position, float Radius, uint Parent)> trunk = baseHeight > 0f ? [(Vector3.Zero, radius, 0u)] : [];
            return count is 0 ? refusal.Refused(nameof(Tree)) : trunk + LanguageExt.Seq.createRange<field_branch_station>(rows.Span[..(int)count])
                .Map(row => (Position: row.position, Radius: row.radius, Parent: row.parent + (uint)trunk.Count)).Strict();
        }
    }
}
