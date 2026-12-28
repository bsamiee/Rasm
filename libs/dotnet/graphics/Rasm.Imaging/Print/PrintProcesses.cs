using System.Numerics;
using Rasm.Imaging.Media;

namespace Rasm.Imaging.Print;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PrintProcesses {
    private static Vector3 Density(Vector3 light) => -Vector3.Log(Vector3.Max(light, new Vector3(1e-3f))) / float.Log(10f);

    extension(Print_process process) {
        public Print_process Screened(Func<Print_screen, Print_screen> change) => process with {
            plates = System.Array.ConvertAll(((ReadOnlySpan<Print_plate>)process.plates).ToArray(), plate => plate with { screen = change(plate.screen) }),
        };

        public Print_process Inked(Seq<Vector3> lights) => process with {
            plates = ((ReadOnlySpan<Print_plate>)process.plates).ToArray().Select((plate, index) => lights.Count > index
                ? plate with { ink = plate.ink with { printed = MediaTypes.reflectance_white_board, sheet = MediaTypes.reflectance_white_board, density = Density(lights[index]) } } : plate).ToArray(),
        };

        public Print_process On(Vector3 light) => process with { stock = process.stock with { reflectance = MediaTypes.reflectance_white_board, density = Density(light) } };
    }
}
