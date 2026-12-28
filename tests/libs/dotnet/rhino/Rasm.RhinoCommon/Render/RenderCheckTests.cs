using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderCheckTests(Fixtures fixtures) {
    [Fact]
    public async Task PreflightKeepsRefusalsInCheckOrderWithTheirJobNumbersAndExcludesCautionsFromFailure() {
        RenderJob view = new() { View = RenderView.Named("Absent") };
        RenderJob snapshot = new() { View = RenderView.Snapshot("Absent"), Overscan = 0.1d };
        RenderCheck advice = new(static _ => IO.pure(Seq(new RenderFinding(Fault.Of(RhinoReason.Unavailable, nameof(RenderCheck))))));

        Seq<RenderFinding> findings = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            new RenderPlan(doc, [new RenderJob(), view, snapshot]).Check(Some(Seq(RenderCheck.OverscanPossible, advice, RenderCheck.ViewExists)))));

        Assert.Equal<Seq<int>>([[2], [], [1], [2]], findings.Map(static finding => finding.Jobs));
        Assert.Equal([RhinoReason.Unsupported, RhinoReason.Missing, RhinoReason.Missing],
            RenderFinding.Accepted(findings).RequireFailure().Failures<Fault<RhinoReason>>().Choose(static refusal => refusal.Reason));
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

        Seq<RenderFinding> findings = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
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
            from found in new RenderPlan(doc, []).Check(Some(Seq(RenderCheck.LinksReadable)))
            select found));

        Seq<object?> subjects = findings.Map(static finding => {
            Assert.True(finding.Refuses);
            Fault<RhinoReason> refusal = Assert.IsType<Fault<RhinoReason>>(finding.Reason);
            Assert.Equal(Some(RhinoReason.Unreadable), refusal.Reason);
            return refusal.Subject;
        }).Strict();
        Assert.Equal(2, subjects.Count);
        Assert.Equal(("missing", Some(missing)), Assert.Single(subjects.OfType<(string, Option<string>)>()));
        Assert.Equal(toHashSet(Seq(first, last)), toHashSet(Assert.Single(subjects.OfType<Seq<string>>())));

        static void Save(string path, params Seq<string> references) {
            using File3dm model = new();
            _ = model.Objects.AddPoint(Point3d.Origin);
            references.Iter(file => model.AllInstanceDefinitions.AddLinked(file, Path.GetFileNameWithoutExtension(file), ""));
            Assert.True(model.Write(path, new File3dmWriteOptions()));
        }
    }
}
