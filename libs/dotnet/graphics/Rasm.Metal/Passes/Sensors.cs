using Rasm.Imaging.Filters;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Sensors {
    internal static IO<Unit> Captured(Target target, ImageFilter.Captured pass)
        => from infrared in pass.Infrared.Traverse(target.Scope.Image).As()
           from lamp in pass.Lamp.Traverse(target.Scope.Image).As()
           from exposed in target.Scope.Record(nameof(Planners.imaging_sensor_plan),
               _ => pass.Camera.Parameters(working: pass.Working, seed: pass.Frame.Parameters(),
                   origin: pass.Window.Map(static held => new metal_grid_origin { x = (uint)held.Origin.X, y = (uint)held.Origin.Y }).IfNone(default(metal_grid_origin)),
                   whole: pass.Window.Map(static held => new metal_grid_origin { x = (uint)held.Extent.Width, y = (uint)held.Extent.Height }).IfNone(default(metal_grid_origin))), target.Extent,
               ((uint)imaging_sensor_role.picture, target.Destination), [
                   ((uint)imaging_sensor_role.scene, target.Source), ((uint)imaging_sensor_role.infrared, infrared), ((uint)imaging_sensor_role.lamp, lamp),
               ])
           select exposed;
}
