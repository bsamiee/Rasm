using Rasm.RhinoCommon.Documents.Files;
using Rasm.Storage.Files;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class WorksessionsTests(Fixtures fixtures) {
    [Fact]
    public async Task AWorksessionTakesAnEditWholeAndNothingOfARefusedOne() {
        FilePath path = FilePath.From(await fixtures.PathAsync("coordination.rws")).ThrowIfFail();
        FilePath active = FilePath.From(await fixtures.PathAsync("main.3dm")).ThrowIfFail();
        FilePath linked = FilePath.From(await fixtures.PathAsync("survey.3dm")).ThrowIfFail();
        using WorksessionFileModel model = new(active) { IsActive = true };
        using WorksessionFileModel reference = new(linked);
        await RhinoHost.RunAsync(Worksessions.Edit(path, session => IO.lift(() => {
            session.AddModel(model);
            session.AddModel(reference);
        })));

        Error refusal = Error.New(nameof(AWorksessionTakesAnEditWholeAndNothingOfARefusedOne));
        Assert.Same(refusal, await Worksessions.Edit(path, session => IO.lift(session.ClearModels) >> IO.fail<Unit>(refusal)).RequireFailureAsync());

        using WorksessionFile reopened = Assert.IsType<WorksessionFile>(WorksessionFile.Read(path));
        using WorksessionFileModel held = reopened.GetModel(reopened.ActiveModelIndex);
        using WorksessionFileModel sibling = reopened.GetModel(1);
        Assert.Equal((active, linked), (FilePath.From(held.FullPath).ThrowIfFail(), FilePath.From(sibling.FullPath).ThrowIfFail()));
    }
}
