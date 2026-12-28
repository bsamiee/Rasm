using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderCheckTests(Fixtures fixtures) {
    [Fact]
    public async Task RefusalsKeepTheOrderOfTheChecksAndTheNumberOfTheirJobAndACautionRefusesNothing() {
        RenderJob view = new() { View = Some<RenderView>(new RenderView.Named("Absent")) };
        RenderJob snapshot = new() { View = Some<RenderView>(new RenderView.Snapshot("Absent")), Overscan = 0.1d };
        RenderCheck advice = new(static _ => IO.pure(Seq(new RenderFinding(CheckGrade.Caution, Fault.Of(RhinoReason.Unavailable, nameof(CheckGrade.Caution))))));

        RenderFindings findings = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            RenderFindings.Of(new RenderPlan(doc, [new RenderJob(), view, snapshot], []), Some(Seq(RenderCheck.OverscanPossible, advice, RenderCheck.ViewExists)))));

        Assert.Equal<Seq<int>>([[2], [], [1], [2]], findings.Found.Map(static finding => finding.Jobs));
        Assert.Equal([RhinoReason.Unsupported, RhinoReason.Missing, RhinoReason.Missing],
            findings.Accepted.RequireFailure().Failures<Fault<RhinoReason>>().Choose(static refusal => refusal.Reason));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ABrokenLinkDoesNotHideACycleOrMakeTheParentPartOfIt(bool selfReference) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string root = Path.Join(folder.FullName, "parent.3dm");
        string first = Path.Join(folder.FullName, "first.3dm");
        string last = selfReference ? first : Path.Join(folder.FullName, "last.3dm");
        string missing = Path.Join(folder.FullName, "missing.3dm");

        RenderFindings findings = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from linked in IO.lift(() => {
                Save(root);
                using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
                using FileReference path = FileReference.CreateFromFullPath(root);
                Assert.True(doc.InstanceDefinitions.ModifySourceArchive(doc.InstanceDefinitions.Add("Parent", "", Point3d.Origin, [line]), path,
                    InstanceDefinitionUpdateType.LinkedAndEmbedded, InstanceDefinitionLayerStyle.None, quiet: true));
                Save(missing);
                Save(first);
                Save(last, first);
                Save(first, last);
                Save(root, missing, first);
                File.Delete(missing);
            })
            from found in RenderFindings.Of(new RenderPlan(doc, [], []), Some(Seq(RenderCheck.LinksReadable)))
            select found));

        Seq<Fault<RhinoReason>> refusals = findings.Accepted.RequireFailure().Failures<Fault<RhinoReason>>();
        Assert.Equal([RhinoReason.Unreadable, RhinoReason.Unreadable], refusals.Choose(static refusal => refusal.Reason));
        Assert.Equal(("missing", Some(missing)), Assert.IsType<(string, Option<string>)>(refusals[0].Subject));
        Assert.Equal(toHashSet(Seq(first, last)), toHashSet(Assert.IsType<Seq<string>>(refusals[1].Subject)));

        static void Save(string path, params Seq<string> references) {
            using File3dm model = new();
            _ = model.Objects.AddPoint(Point3d.Origin);
            references.Iter(file => model.AllInstanceDefinitions.AddLinked(file, Path.GetFileNameWithoutExtension(file), ""));
            Assert.True(model.Write(path, new File3dmWriteOptions()));
        }
    }
}
