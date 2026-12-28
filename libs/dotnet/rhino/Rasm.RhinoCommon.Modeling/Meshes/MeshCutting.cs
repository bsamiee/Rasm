using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Units;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeshCutting {
    public HostSetting SplitAtCoplanar { get; init; }

    public HostSetting CreateNgons { get; init; }

    public bool CompleteOpenCuts { get; init; }

    internal bool Unchanged => SplitAtCoplanar is HostSetting.Kept && CreateNgons is HostSetting.Kept && !CompleteOpenCuts;

    internal static Seq<Finding> Diagnostics(MeshSplitOptions options)
        => Diagnostics(Conversions.Rows(options.OpenCutEnds), Conversions.Present(options.TextLog.ToString()));

    internal static Seq<Finding> Diagnostics(Seq<Point3d> openCutEnds, Option<string> log)
        => log.Map(static Finding (text) => new Finding.Log(text)).ToSeq() + Finding.Locations((DefectKind.BadIntersections, openCutEnds));

    internal IO<T> Options<T>(Conditions conditions, Func<T> fresh) where T : MeshSplitOptions
        => from log in use(static () => new TextLog())
           from token in cancelToken
           let options = fresh()
           from chosen in IO.lift(() => (
                   SplitAtCoplanar.Apply(unit, enabled => ignore(options.SplitAtCoplanar = enabled)),
                   CreateNgons.Apply(unit, enabled => ignore(options.CreateNgons = enabled)))
               .Apply(static (_, _) => unit).As())
           from configured in IO.lift(() => {
               options.Tolerance = conditions.Tolerances.MeshIntersection;
               options.CancellationToken = token;
               options.TextLog = log;
               options.CompleteOpenCuts = CompleteOpenCuts;
               options.RequestOpenCutEnds = true;
               conditions.Progress.Iter(reporter => options.ProgressReporter = reporter);
           })
           select options;
}
