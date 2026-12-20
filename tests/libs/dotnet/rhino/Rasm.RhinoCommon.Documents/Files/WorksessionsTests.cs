using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Files;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class WorksessionsTests(Fixtures fixtures) {
    [Fact]
    public async Task ARefusedEditCannotPublishAPartlyClearedWorksession() {
        FilePath path = FilePath.From(await fixtures.PathAsync("coordination.rws")).ThrowIfFail();
        FilePath active = FilePath.From(await fixtures.PathAsync("main.3dm")).ThrowIfFail();
        FilePath linked = FilePath.From(await fixtures.PathAsync("survey.3dm")).ThrowIfFail();
        using WorksessionFile original = new();
        using WorksessionFileModel model = new(active) { IsActive = true };
        using WorksessionFileModel reference = new(linked);
        original.AddModel(model);
        original.AddModel(reference);
        Assert.True(original.Write(path));

        Error refusal = Error.New(nameof(ARefusedEditCannotPublishAPartlyClearedWorksession));
        Error failure = await Worksessions.Edit(path, session => IO.lift(session.ClearModels)
            >> IO.lift(() => Assert.Equal(0, session.ModelCount)) >> IO.fail<Unit>(refusal)).RequireFailureAsync();

        Assert.Same(refusal, failure);
        using WorksessionFile reopened = Assert.IsType<WorksessionFile>(WorksessionFile.Read(path));
        using WorksessionFileModel held = reopened.GetModel(reopened.ActiveModelIndex);
        using WorksessionFileModel sibling = reopened.GetModel(1);
        Assert.Equal(active, FilePath.From(held.FullPath).ThrowIfFail());
        Assert.Equal(linked, FilePath.From(sibling.FullPath).ThrowIfFail());
    }
}
