using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Sessions;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LinkTests(Fixtures fixtures) {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ABrokenLinkDoesNotHideACycleOrMakeTheParentPartOfIt(bool selfReference) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string root = Path.Join(folder.FullName, "parent.3dm");
        string first = Path.Join(folder.FullName, "first.3dm");
        string last = selfReference ? first : Path.Join(folder.FullName, "last.3dm");
        string missing = Path.Join(folder.FullName, $"{Guid.NewGuid():N}.3dm");

        RenderFindings findings = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from linked in IO.lift(() => {
                Save(root);
                using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
                int index = doc.InstanceDefinitions.Add(nameof(LinkTests), "", Point3d.Origin, [line]);
                using FileReference path = FileReference.CreateFromFullPath(root);
                Assert.True(doc.InstanceDefinitions.ModifySourceArchive(index, path, InstanceDefinitionUpdateType.LinkedAndEmbedded,
                    InstanceDefinitionLayerStyle.None, quiet: true));
                Save(missing);
                Save(first);
                Save(last, first);
            })
            from closed in when(!selfReference, IO.lift(() => Save(first, last))).As()
            from broken in IO.lift(() => {
                Save(root, missing, first);
                File.Delete(missing);
            })
            from found in RenderFindings.Of(new RenderPlan(doc, [], []), Some(Seq(StandardCheck.LinksReadable.Check())))
            select found));

        static void Save(string path, params Seq<string> references) {
            using File3dm model = new();
            _ = model.Objects.AddPoint(Point3d.Origin);
            references.Iter(file => model.AllInstanceDefinitions.AddLinked(file, Path.GetFileNameWithoutExtension(file), ""));
            Assert.True(model.Write(path, new File3dmWriteOptions()));
        }

        Seq<object?> subjects = findings.Found.Map(static finding => {
            Assert.Equal(CheckGrade.Refusal, finding.Grade);
            Fault<RhinoReason> error = Assert.IsType<Fault<RhinoReason>>(finding.Reason);
            Assert.Equal(Some(RhinoReason.Unreadable), error.Reason);
            return error.Subject;
        }).Strict();
        Assert.Equal(2, subjects.Count);
        Assert.Equal(Some(missing), Assert.Single(subjects.OfType<(string, Option<string>)>()).Item2);
        Assert.Equal(toHashSet(Seq(first, last)), toHashSet(Assert.Single(subjects.OfType<Seq<string>>())));
    }
}
