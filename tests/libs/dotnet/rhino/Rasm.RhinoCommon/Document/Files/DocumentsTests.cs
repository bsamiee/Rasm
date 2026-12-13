using Rasm.RhinoCommon.Document.Files;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Document.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DocumentsTests(Fixtures fixtures) {

    // --- [SCOPES]

    private static readonly Error s_refused = Error.New("body refused");

    private static IO<Fixture<RhinoDoc>> Headless { get; } =
        from doc in IO.lift(static () => Conversions.Required(RhinoDoc.CreateHeadless(file3dmTemplatePath: null))).OnUiThread()
        select new Fixture<RhinoDoc>(doc, _ => IO.lift(doc.Dispose).OnUiThread());

    [Fact]
    public async Task ArchiveScopeReadsThePersistedModelAndClosesItsDocument() {
        (uint serial, Fin<Point3d[]> read) = await ArchivedAsync(static points => IO.pure(points));
        Assert.Equal([new Point3d(1.5, -2.25, 4)], read.ThrowIfFail());
        Assert.False(await OpenAsync(serial));
    }

    [Fact]
    public async Task ArchiveScopeClosesItsDocumentWhenTheBodyFailsAndKeepsTheBodyError() {
        (uint serial, Fin<Point3d[]> read) = await ArchivedAsync(static _ => IO.fail<Point3d[]>(s_refused));
        Assert.Equal(s_refused, read.RequireFailure().Single<Error>());
        Assert.False(await OpenAsync(serial));
    }

    [Fact]
    public async Task LiveScopeLeavesTheDocumentItWasGivenOpen() {
        RhinoDoc doc = await fixtures.TakeAsync(Headless);
        uint serial = doc.RuntimeSerialNumber;
        Assert.Equal(serial, await RhinoHost.RunAsync(Documents.With(new DocumentSource.Live(doc), static held => IO.pure(held.RuntimeSerialNumber))));
        Assert.True(await OpenAsync(serial));
    }

    [Fact]
    public async Task LiveScopeLeavesTheDocumentItWasGivenOpenWhenTheBodyFails() {
        RhinoDoc doc = await fixtures.TakeAsync(Headless);
        uint serial = doc.RuntimeSerialNumber;
        Assert.Equal(s_refused, (await Documents.With(new DocumentSource.Live(doc), static _ => IO.fail<uint>(s_refused)).RequireFailureAsync()).Single<Error>());
        Assert.True(await OpenAsync(serial));
    }

    [Fact]
    public async Task HeadlessTemplateOfAnotherFormatFailsAsUnreadable() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string template = Path.Combine(folder.FullName, "template.txt");
        await File.WriteAllTextAsync(template, nameof(HeadlessTemplateOfAnotherFormatFailsAsUnreadable), TestContext.Current.CancellationToken);
        Assert.Equal(RhinoReason.Unreadable, (await IO.lift(InputPath.Of(template)).Bind(static path => Documents.With(new DocumentSource.Headless(Some(path)), static doc => IO.pure(doc.RuntimeSerialNumber))).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);
    }

    // --- [SCRIPTS]

    [Fact]
    public async Task ScriptedRefusesAHeadlessDocumentAsUnsupported()
        => Assert.Equal(RhinoReason.Unsupported, (await RhinoHost.Headless(static held => IO.lift(() => Documents.Scripted(held))).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ScriptRunsItsCommandInTheViewedDocumentItNames() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Seq<double> lines = await RhinoHost.RunAsync((
            from view in IO.lift(() => Conversions.Required(doc.Views.Add(nameof(DocumentsTests), DefinedViewportProjection.Perspective, new System.Drawing.Rectangle(0, 0, 600, 400), floating: true)))
            from scripted in Documents.RunScript(doc, "-_Line 0,0,0 10,0,0", echo: false, display: None)
            select toSeq(doc.Objects.FindByObjectType(ObjectType.Curve)).Map(static found => ((Curve)found.Geometry).GetLength()).Strict()).OnUiThread());
        Assert.Equal(10d, Assert.Single(lines), RhinoMath.SqrtEpsilon * 10d);
    }

    // --- [ARCHIVES]

    private async Task<(uint Serial, Fin<Point3d[]> Read)> ArchivedAsync(Func<Point3d[], IO<Point3d[]>> body) {
        string archive = Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "model.3dm");
        using (File3dm model = new()) {
            model.Objects.AddPoint(new Point3d(1.5, -2.25, 4));
            Assert.True(model.Write(archive, new File3dmWriteOptions()));
        }

        Atom<uint> serial = Atom(0u);
        Fin<Point3d[]> read = await RhinoHost.RunSafeAsync(
            IO.lift(InputPath.Of(archive)).Bind(path => Documents.With(new DocumentSource.Archive(path, None), doc =>
                IO.lift(() => {
                    serial.Swap(_ => doc.RuntimeSerialNumber);
                    return doc.Objects.Select(static held => ((Point)held.Geometry).Location).ToArray();
                }).Bind(body))));
        Assert.NotEqual(0u, serial.Value);
        return (serial.Value, read);
    }

    private static Task<bool> OpenAsync(uint serial) => RhinoHost.RunAsync(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(serial) is not null).OnUiThread());
}
