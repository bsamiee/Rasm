using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Contents;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Purges {
    public static IO<PurgeStatistics> Purge(RhinoDoc doc, PurgeFilter filter = PurgeFilter.All) => IO.lift(() => doc.Purge(filter, quiet: true));

    public static IO<int> PurgeHistory(RhinoDoc doc, Option<ObjectTarget> objects = default)
        => objects.Match(
            Some: target => target.In(doc).Bind(found => IO.lift(() => doc.PurgeObjectHistory(found))),
            None: () => IO.lift(() => doc.PurgeObjectHistory()));

    public static IO<(bool Sound, string Report)> Audit(RhinoDoc doc, bool repair = false)
        => use(static () => new TextLog()).Bind(log => IO.lift(() => (Sound: doc.Audit(log, repair), Report: log.ToString()))).Bracket();
}
