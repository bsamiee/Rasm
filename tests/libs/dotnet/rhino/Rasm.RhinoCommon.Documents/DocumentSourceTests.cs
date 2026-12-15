using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DocumentSourceTests(Fixtures fixtures) {

    // --- [SCOPES]

    private static readonly Error s_refused = Error.New("body refused");

    private static IO<Fixture<RhinoDoc>> Headless { get; } =
        from doc in IO.lift(static () => Conversions.Required(RhinoDoc.CreateHeadless(file3dmTemplatePath: null))).OnMainThread
        select new Fixture<RhinoDoc>(doc, _ => IO.lift(doc.Dispose).OnMainThread);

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
        Assert.Equal(serial, await RhinoHost.RunAsync(new DocumentSource.Live(doc).Use(static held => IO.pure(held.RuntimeSerialNumber))));
        Assert.True(await OpenAsync(serial));
    }

    [Fact]
    public async Task LiveScopeLeavesTheDocumentItWasGivenOpenWhenTheBodyFails() {
        RhinoDoc doc = await fixtures.TakeAsync(Headless);
        uint serial = doc.RuntimeSerialNumber;
        Assert.Equal(s_refused, (await new DocumentSource.Live(doc).Use(static _ => IO.fail<uint>(s_refused)).RequireFailureAsync()).Single<Error>());
        Assert.True(await OpenAsync(serial));
    }

    [Fact]
    public async Task HeadlessTemplateOfAnotherFormatFailsAsUnreadable() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string template = Path.Combine(folder.FullName, "template.txt");
        await File.WriteAllTextAsync(template, nameof(HeadlessTemplateOfAnotherFormatFailsAsUnreadable), TestContext.Current.CancellationToken);
        Assert.Equal(RhinoReason.Unreadable, (await IO.lift(FilePath.From(template)).Bind(static path => new DocumentSource.Headless(Some(path)).Use(static doc => IO.pure(doc.RuntimeSerialNumber))).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);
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
            IO.lift(FilePath.From(archive)).Bind(path => new DocumentSource.Read(path).Use(doc =>
                IO.lift(() => {
                    serial.Swap(_ => doc.RuntimeSerialNumber);
                    return doc.Objects.Select(static held => ((Point)held.Geometry).Location).ToArray();
                }).Bind(body))));
        Assert.NotEqual(0u, serial.Value);
        return (serial.Value, read);
    }

    private static Task<bool> OpenAsync(uint serial) => RhinoHost.RunAsync(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(serial) is not null).OnMainThread);
}
