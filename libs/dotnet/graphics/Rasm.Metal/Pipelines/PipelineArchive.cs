using System.IO.Hashing;
using CoreFoundation;
using Foundation;
using Metal;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class PipelineArchive(IMTL4Compiler compiler, IMTL4PipelineDataSetSerializer binaries, DirectoryInfo folder, Seq<IMTL4Archive> stored) : IDisposable {
    private static readonly TimeSpan s_quiet = TimeSpan.FromSeconds(4);
    private static readonly DispatchQueue s_saving = DispatchQueue.GetGlobalQueue(DispatchQualityOfService.Utility);
    private static readonly Lock s_compiling = new();

    private int _compiled;
    private int _saved;

    // --- [OPENING]

    internal static Fin<PipelineArchive> Open(IMTLDevice device)
        => Fault.Unless(device.SupportsFamily(MTLGpuFamily.Metal4), MetalReason.Missing, device.Name).Bind(_ => Try.lift(() => Opened(device, Folder())).Run());

    private static Fin<PipelineArchive> Opened(IMTLDevice device, DirectoryInfo folder) {
        using MTL4PipelineDataSetSerializerDescriptor captured = new() { Configuration = MTL4PipelineDataSetSerializerConfiguration.Binaries };
        IMTL4PipelineDataSetSerializer binaries = device.CreatePipelineDataSetSerializer(captured);
        using MTL4CompilerDescriptor descriptor = new() { PipelineDataSetSerializer = binaries };
        return PipelineCache.Refused(device.CreateCompiler(descriptor, out NSError? error), error, device.Name)
            .Map(compiler => new PipelineArchive(compiler, binaries, folder, (folder.Exists ? toSeq(folder.GetFiles()) : []).Choose(file => {
                using NSUrl location = NSUrl.FromFilename(file.FullName);
                return Optional(device.CreateArchive(location, out _));
            }).Strict()));
    }

    internal static DirectoryInfo Folder() {
        Type owner = typeof(PipelineArchive);
        UInt128 version = new XxHash128().Id(owner.Module.ModuleVersionId).Text(NSProcessInfo.ProcessInfo.OperatingSystemVersionString).GetCurrentHashAsUInt128();
        return new(Path.Join(Environment.GetFolderPath(Environment.SpecialFolder.InternetCache),
            NSBundle.MainBundle.BundleIdentifier ?? Path.GetFileName(Environment.ProcessPath), owner.Assembly.GetName().Name, $"{version:x32}"));
    }

    // --- [COMPILING]

    internal Fin<T> Built<T>(Func<IMTL4Archive, T?> found, Func<IMTL4Compiler, (T? Made, NSError? Error)> made, object subject) where T : class {
        lock (s_compiling)
            return stored.Choose(archive => Optional(found(archive))).Head.Match(Some: Fin.Succ, None: () => {
                (T? compiled, NSError? error) = made(compiler);
                return PipelineCache.Refused(compiled, error, subject).Map(Recorded);
            });
    }

    private T Recorded<T>(T made) {
        int count = ++_compiled;
        s_saving.DispatchAfter(new DispatchTime(DispatchTime.Now, s_quiet), () => _ = Saved(count));
        return made;
    }

    private Fin<Unit> Saved(int count) {
        lock (s_compiling)
            return count == _saved || count != _compiled ? unit : Try.lift(() => {
                _saved = count;
                folder.Create();
                Optional(folder.Parent).ToSeq().Bind(static parent => toSeq(parent.GetDirectories())).Filter(other => !string.Equals(other.Name, folder.Name, StringComparison.Ordinal)).Iter(static old => old.Delete(recursive: true));
                using NSUrl location = NSUrl.FromFilename(Path.Join(folder.FullName, $"{Guid.CreateVersion7()}.metallib"));
                return binaries.SerializeAsArchiveAndFlush(location, out _);
            }).Run().Map(static _ => unit);
    }

    public void Dispose() {
        _ = Saved(_compiled);
        stored.Iter(static archive => archive.Dispose());
        compiler.Dispose();
        binaries.Dispose();
    }
}
