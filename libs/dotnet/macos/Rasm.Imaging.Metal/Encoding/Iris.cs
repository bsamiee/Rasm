using System.Runtime.InteropServices;
using Rasm.Imaging.Filtering;

namespace Rasm.Imaging.Metal.Encoding;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
public readonly record struct IrisTerms(int Blades, float Rotation, float Roundness, float Obstruction, float Squeeze, float Circumradius) {
    public static IrisTerms Of(Iris iris) =>
        new(iris.Blades, (float)double.Ieee754Remainder(iris.Rotation, double.Tau / iris.Blades), (float)iris.Roundness, (float)iris.Obstruction, (float)iris.Squeeze, (float)iris.Circumradius);
}
