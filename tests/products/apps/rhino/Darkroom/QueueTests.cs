using Darkroom.Queue;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.Testing;
using Xunit;

namespace Darkroom.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class QueueTests {
    [Fact]
    public void PackagedJobLocationRequiresTheSameSavedDocumentAsItsRelativeOutput() {
        OutputFolder jobs = QueueTarget.Jobs(new OutputFolder.BesideDocument([NamePart.Create("renders")]));
        Option<FilePath> saved = FilePath.From(Path.GetFullPath(Path.Join("project", "building.3dm"))).ToOption();

        Assert.Equal(Path.GetFullPath(Path.Join("project", "renders", "jobs")), jobs.Of(saved).ThrowIfFail().To());
        Expect.FailedReason(jobs.Of(None), RhinoReason.Missing);
    }
}
