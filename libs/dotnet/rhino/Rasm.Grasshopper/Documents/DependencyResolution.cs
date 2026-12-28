using Grasshopper2.Doc;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DependencyResolution {
    extension(DocumentDependencies dependencies) {
        public IO<DependencyData> Resolve(IDocumentObject origin, Solution solution, FilePath file, string name)
            => IO.lift(() => Try.lift(() => dependencies.ResolveDependency(origin, solution, file.To(), name)).Run()
                .MapFail(error => error.HasException<DependencyNotFoundException>()
                    ? Fault.Of(RhinoReason.Missing, (file, name), inner: error)
                    : Fault.Of(RhinoReason.Unreadable, (file, name), inner: error))).OnMainThread;
    }
}
