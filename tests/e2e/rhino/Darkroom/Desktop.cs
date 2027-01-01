using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using System.Threading.Channels;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Host;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Xunit;

namespace Darkroom.Installed.Tests;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RenderPass(string Mode, int Speed, RenderPass? Source = null) {
    internal static RenderPass Animated { get; } = new("animated", 6);
    internal static RenderPass Frozen { get; } = new("frozen", 0);
    internal static RenderPass Job { get; } = new("job", Animated.Speed, Animated);
}

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class Desktop {
    private static readonly StoreCodec<JsonElement> s_record = (JsonTypeInfo<JsonElement>)JsonSerializerOptions.Default.GetTypeInfo(typeof(JsonElement));
    private static readonly string s_application = Configured("RhinoApplication");
    private static readonly Version s_sdkBuild = Version.Parse(Configured("RhinoSdkBuild"));
    private static readonly string s_hostFamily = string.Create(CultureInfo.InvariantCulture, $"{s_sdkBuild.Major}.0");
    private readonly ITestOutputHelper _output;
    private string Root { get; }

    public Desktop(DirectoryInfo folder, ITestOutputHelper output) {
        _output = output;
        Root = folder.FullName;
        string fixture = Path.Combine(Root, Path.GetFileName(typeof(Scene).Assembly.Location));
        File.Copy(typeof(Scene).Assembly.Location, fixture);
        File.WriteAllText(Path.Combine(Root, "RunScene.cs"), $$"""
            // #! csharp
            using System;
            using System.IO;
            using System.Runtime.Loader;
            try {
                var assembly = new AssemblyLoadContext("{{nameof(Scene)}}").LoadFromAssemblyPath({{JsonSerializer.Serialize(fixture)}});
                var entry = assembly.GetType("{{typeof(Scene).FullName}}", true).GetMethod("{{nameof(Scene.Start)}}");
                ((Action)entry.CreateDelegate(typeof(Action)))();
            } catch (Exception error) {
                var root = Environment.GetEnvironmentVariable("DARKROOM_TEST_ROOT");
                var mode = Environment.GetEnvironmentVariable("DARKROOM_TEST_MODE");
                var report = Path.Combine(root, mode + ".report");
                File.WriteAllText(report + ".tmp", error.ToString());
                File.Move(report + ".tmp", report, overwrite: true);
                Rhino.RhinoApp.Exit(false);
            }
            """);
    }

    private static string Configured(string key) => AppContext.GetData(key) as string ?? throw new InvalidOperationException($"Missing test runtime setting {key}");

    private static string Parent(string path) => Path.GetDirectoryName(path) ?? throw new InvalidOperationException($"Expected a parent folder for {path}");

    // --- [RUNS]

    public async Task<string[]> RenderAsync(RenderPass pass, string[] phases) {
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        _output.WriteLine(await ExecuteAsync(pass, cancellation).ConfigureAwait(false));
        string scene = (pass.Source ?? pass).Mode;
        string[] images = [.. Directory.EnumerateFiles(Root).Where(static path => Path.GetExtension(path) is ".png" or ".exr").Order(StringComparer.Ordinal)];
        Assert.Equal(phases.Length * 2, images.Length);
        ProcessStartInfo probe = StartInfo("uv", [
            "run", "--isolated", "--locked", "--only-group", "media", "python", "-E",
            Path.Combine(AppContext.BaseDirectory, "rendered_frames.py"), "--artifacts", Configured("FrameArtifacts"),
            .. phases.SelectMany((phase, frame) => new[] {
                "--frame", Image(frame, ".png"), Image(frame, ".exr"),
                Path.Combine(Root, string.Create(CultureInfo.InvariantCulture, $"{pass.Mode}.{frame}.rgba")), phase,
            }),
        ], Configured("RepositoryRoot"));
        _output.WriteLine(await CheckedAsync(probe, cancellation).ConfigureAwait(false));
        return images;

        string Image(int frame, string extension) => Assert.Single(images, path => {
            string stem = Path.GetFileNameWithoutExtension(path);
            return stem.StartsWith(scene + "_", StringComparison.Ordinal) && Path.GetExtension(path).Equals(extension, StringComparison.Ordinal)
                && int.TryParse(stem.AsSpan(stem.LastIndexOf('.') + 1), NumberStyles.None, CultureInfo.InvariantCulture, out int number) && frame == number;
        });
    }

    private async Task<string> ExecuteAsync(RenderPass pass, CancellationToken cancellation) {
        string mode = pass.Mode;
        bool replay = pass.Source is not null;
        string contents = Path.Combine(s_application, "Contents");
        ProcessStartInfo plist = StartInfo("/usr/bin/plutil", ["-convert", "json", "-o", "-", Path.Combine(contents, "Info.plist")], Root);
        JsonElement bundle = JsonElement.Parse(await CheckedAsync(plist, cancellation).ConfigureAwait(false));
        string Required(string key) => bundle.GetProperty(key).GetString() ?? throw new InvalidDataException($"Rhino's Info.plist lacks {key}.");
        Version hostBuild = Version.Parse(Required("CFBundleVersion"));
        Assert.True(hostBuild.Major == s_sdkBuild.Major && hostBuild >= s_sdkBuild,
            string.Create(CultureInfo.InvariantCulture,
                $"Rhino {hostBuild} at {s_application} is incompatible with RhinoCommon {s_sdkBuild}. Tests require Rhino {s_sdkBuild.Major} at or above {s_sdkBuild}."));
        string home = Directory.CreateDirectory(Path.Combine(Root, mode + "-home")).FullName;
        string support = Path.Combine(home, "Library", "Application Support");
        DirectoryInfo source = RhinoProfile.ApplicationSupport;
        RhinoProfile.Seed(Directory.CreateDirectory(support), hostBuild.Major, source);
        string[] shells = await InstallAsync(home, support, source, hostBuild, cancellation).ConfigureAwait(false);
        if (pass == RenderPass.Frozen)
            (shells[0], shells[1]) = (shells[1], shells[0]);
        System.Array.ForEach(shells[1..], path => Directory.Move(Parent(path), Path.Join(home, Path.GetFileName(path))));
        string script = Path.Combine(Root, "RunScene.cs");
        ProcessStartInfo start = Isolated(Path.Combine(contents, "MacOS", Required("CFBundleExecutable")), [
            "-batchmode", "-nosplash", "-runscript", $"_-ScriptEditor _Run \"{script}\"",
        ], home, source);
        start.Environment["RHINOCODE_BLOCK_INTERNET"] = bool.TrueString;
        start.Environment["DARKROOM_TEST_ROOT"] = Root;
        start.Environment["DARKROOM_TEST_MODE"] = mode;
        start.Environment["DARKROOM_TEST_SDK_BUILD"] = s_sdkBuild.ToString();
        start.Environment["DARKROOM_TEST_SHELLS"] = JsonSerializer.Serialize(shells);
        string queue = Path.Combine(Root, replay ? Scene.ReplayFolder : Scene.QueueFolder);
        if (replay)
            start.Environment["DARKROOM_RENDER_QUEUE"] = queue;
        else {
            Stripes stripes = Stripes.Default with { Speed = pass.Speed, Phase = 0.125f, Wavelength = ShortSideLength.Create(0.25f), Colors = Ramps.Grayscale };
            EffectCatalog catalog = EffectCatalog.Standard;
            start.Environment["DARKROOM_TEST_GRADE"] = JsonSerializer.Serialize(catalog.Chain(ImageFormation.Default, stripes).ThrowIfFail(), catalog.Info);
        }

        string report = Path.Combine(Root, $"{mode}.report");
        try {
            return await CheckedAsync(start, cancellation, (report, ReceiptAsync)).ConfigureAwait(false);
        } catch (Exception error) {
            throw new InvalidOperationException($"{mode} Rhino run failed.\n{error.Message}\n{Diagnostic(report)}\nQueue folder {queue} exists: {Directory.Exists(queue)}", error);
        }

        async Task<string> ReceiptAsync(int id, string output, string errors) {
            string[] receipt = await File.ReadAllLinesAsync(Path.Combine(Root, $"{mode}.host"), cancellation).ConfigureAwait(false);
            Assert.Equal(id, int.Parse(receipt[0], CultureInfo.InvariantCulture));
            Assert.True(Scene.DirectoryUnder(support, receipt[1]), $"Darkroom's settings escaped the scratch profile at {receipt[1]}");

            WorkItem<JsonElement, JsonElement> job = Assert.Single(await new FolderAddress(FolderPath.From(queue).ThrowIfFail())
                .Use(IO.lift(TimeProvider.System.GetCurrentInstant), static store => store.Run(Work.Inspect("renders", s_record, s_record)))
                .RunAsync(cancellation).ConfigureAwait(false));
            Assert.Equal(WorkStatus.Completed, job.Status);
            Assert.Empty(Directory.EnumerateFiles(queue, "*.3dm", SearchOption.AllDirectories));
            if (!replay)
                _ = Assert.Single(Directory.EnumerateFiles(Path.Combine(Root, Scene.ReplayFolder), "*.3dm", SearchOption.AllDirectories));
            JsonElement[] rendered = [.. Assert.Single(job.Checkpoint.ToSeq()).GetProperty("Rendered").EnumerateArray()];
            Assert.Equal(Enumerable.Range(0, Scene.FrameCount), rendered.Select(static frame => frame.GetProperty("Number").GetInt32()));
            string timing = $"[{string.Join(", ", rendered.Select(static frame => frame.GetProperty("Render").GetString()))}]";
            Guid[] sessions = [.. Directory.GetFiles(Root, mode + ".*.session").Order(StringComparer.Ordinal).Select(static path => Guid.Parse(File.ReadAllText(path)))];
            Assert.Equal(Scene.FrameCount, sessions.Length);
            Assert.Equal(sessions.Length, sessions.Distinct().Count());
            Assert.DoesNotContain(Guid.Empty, sessions);
            string[] conflicts = [.. errors.Split('\n').Where(static line => line.Contains(" is implemented in both ", StringComparison.Ordinal)
                && line.Contains(Scene.NativeRhino, StringComparison.Ordinal))];
            Assert.Empty(conflicts);
            Assert.False(Directory.Exists(Path.Combine(home, "McNeel")), $"Rhino used a relative application data path in {home}");
            string render = Scene.ProfileRequested ? ProfileReceipts(pass, output, sessions) : $"{mode} frame durations {timing}";
            string run = $"{string.Join(Environment.NewLine, receipt.Skip(2))}\n{mode} saved render sessions {string.Join(", ", sessions)}\n{render}";
            return replay
                ? run
                : $"{run}\n{mode} viewport display technology {await File.ReadAllTextAsync(Path.Combine(Root, mode + ".viewport"), cancellation).ConfigureAwait(false)}";
        }
    }

    private static async Task ObserveAsync(Process host, string report, CancellationToken cancellation) {
        Channel<Unit> changed = Channel.CreateBounded<Unit>(new BoundedChannelOptions(1) { SingleReader = true, FullMode = BoundedChannelFullMode.DropWrite });
        using FileSystemWatcher receipts = new(Path.GetDirectoryName(report)!, Path.GetFileName(report));
        receipts.Created += Changed;
        receipts.Changed += Changed;
        receipts.Renamed += Changed;
        receipts.Error += (_, args) => changed.Writer.TryComplete(args.GetException());
        receipts.EnableRaisingEvents = true;
        host.Exited += Changed;
        try {
            host.EnableRaisingEvents = true;
            _ = await changed.Reader.ReadAllAsync(cancellation).Prepend(unit).FirstAsync(_ => Finished(host.HasExited), cancellation).ConfigureAwait(false);
        } finally {
            host.Exited -= Changed;
        }

        bool Finished(bool exited) {
            try {
                Assert.StartsWith(Scene.SuccessReceipt, File.ReadAllText(report), StringComparison.Ordinal);
                return exited;
            } catch (IOException) when (!exited) {
                return false;
            }
        }

        void Changed(object? _, EventArgs __) => changed.Writer.TryWrite(unit);
    }

    // --- [INSTALLATION]

    private static async Task<string[]> InstallAsync(string home, string support, DirectoryInfo source, Version hostBuild, CancellationToken cancellation) {
        string yak = Path.Combine(s_application, "Contents", "Resources", "bin", "yak");
        string packages = Path.Combine(support, "McNeel", "Rhinoceros", "packages", s_hostFamily);
        return await Configured("PlugIns").Split(',').ToAsyncEnumerable().Select(async (name, token) => {
            string archive = Distribution(name, hostBuild);
            string local = Path.Combine(home, Path.GetFileName(archive));
            File.Copy(archive, local);
            _ = await CheckedAsync(Isolated(yak, ["install", Path.GetFileName(local)], home, source), token).ConfigureAwait(false);
            string shell = Assert.Single(Directory.GetFiles(packages, name + ".rhp", SearchOption.AllDirectories));
            VerifyInstall(name, local, Parent(shell));
            return shell;
        }).ToArrayAsync(cancellation).ConfigureAwait(false);
    }

    private static string Distribution(string name, Version hostBuild) {
        string folder = Path.Combine(Configured("PackagedArtifacts"), name);
        IGrouping<Version, (string Path, Version Version)>? newest = Directory.EnumerateFiles(folder, "*-rh*-mac.yak", SearchOption.AllDirectories)
            .Select(static path => {
                string release = Path.GetFileNameWithoutExtension(path).Split('-')[^2][2..];
                Version version = Version.Parse(release.Contains('_', StringComparison.Ordinal) ? release.Replace('_', '.') : $"{release}.0");
                return (Path: path, Version: version);
            })
            .Where(archive => archive.Version.Major == hostBuild.Major && archive.Version <= hostBuild)
            .GroupBy(static archive => archive.Version)
            .MaxBy(static release => release.Key);
        return Assert.Single(newest ?? throw new InvalidDataException($"No {name} Yak archive in {folder} supports Rhino {hostBuild} on macOS.")).Path;
    }

    private static void VerifyInstall(string name, string archive, string installed) {
        string published = Path.Combine(Configured("PublishedArtifacts"), name, Configured("ArtifactConfiguration"));
        using ZipArchive package = ZipFile.OpenRead(archive);
        ZipArchiveEntry[] entries = [.. package.Entries.Where(static entry => entry.Name.Length > 0).OrderBy(static entry => entry.FullName, StringComparer.Ordinal)];
        string[] files = [.. entries.Select(static entry => entry.FullName)];
        JsonElement manifest = JsonElement.Parse(File.ReadAllBytes(Path.Combine(published, "yak-files.json")));
        Assert.Equal(files, manifest.GetProperty("mac").EnumerateArray().Select(static path => path.GetString()).Order(StringComparer.Ordinal), StringComparer.Ordinal);
        Assert.Equal(files, Directory.EnumerateFiles(installed, "*", SearchOption.AllDirectories)
            .Select(path => Path.GetRelativePath(installed, path)).Order(StringComparer.Ordinal), StringComparer.Ordinal);
        Assert.All(entries, entry => {
            using Stream contents = entry.Open();
            string digest = Convert.ToHexString(SHA256.HashData(contents));
            Assert.All<string>(entry.FullName is "manifest.yml" ? [installed] : [installed, published], root => {
                string path = Path.Combine(root, entry.FullName);
                using FileStream file = File.OpenRead(path);
                string found = Convert.ToHexString(SHA256.HashData(file));
                Assert.True(string.Equals(digest, found, StringComparison.Ordinal), $"{archive} SHA-256 {digest} differs from {path} SHA-256 {found}");
            });
        });
    }

    // --- [RECEIPTS]

    private static string ProfileReceipts(RenderPass pass, string output, Guid[] sessions) {
        const string Camera = "integrator_init_from_camera";
        const string Intersection = "integrator_intersect_closest";
        bool seed = pass.Source is null;
        string[] expected = [.. seed ? new[] { Scene.CyclesSeed } : [], .. sessions.Select(static session => session.ToString("D", CultureInfo.InvariantCulture))];
        (string device, string render) = Scene.ReadDeviceReceipt(output);
        string[] completed = [.. render.Split('\n', StringSplitOptions.TrimEntries)
            .Where(static line => line.StartsWith(Scene.CyclesReceiptPrefix, StringComparison.Ordinal))
            .Select(static line => line[Scene.CyclesReceiptPrefix.Length..])];
        Assert.Equal(expected, completed, StringComparer.Ordinal);
        string[][] tables = [.. render.Split("\nMetal dispatch stats:", StringSplitOptions.None).Skip(1)
            .Select(Kernels)
            .Where(static rows => rows.Any(static row => Row(row, Camera)))];
        Assert.Equal(completed.Length, tables.Length);
        (long Camera, long Intersection)[] dispatches = [.. tables.Select(static rows => (Dispatches(rows, Camera), Dispatches(rows, Intersection)))];
        return string.Create(CultureInfo.InvariantCulture,
            $"{pass.Mode} Rhino Render Cycles Metal on {device}: {tables.Length} path-tracing queues, {sessions.Length} completed/saved frames{(seed ? " plus seed" : "")}; "
            + $"process totals: {dispatches.Sum(static row => row.Camera)} camera and {dispatches.Sum(static row => row.Intersection)} closest-hit dispatches");

        static string[] Kernels(string table) {
            string body = table.TrimStart('\n');
            int end = body.IndexOf("\n\n", StringComparison.Ordinal);
            Assert.True(end >= 0, "Unterminated Cycles Metal dispatch table.");
            string[] rows = body[..end].Split('\n', StringSplitOptions.TrimEntries);
            Assert.True(rows.Length >= 7, "Incomplete Cycles Metal header or totals.");
            Assert.Equal("Kernel name Total threads Dispatches Avg. T/D Time Time%", string.Join(' ', rows[1].Split(' ', StringSplitOptions.RemoveEmptyEntries)));
            string divider = new('-', rows[1].Length);
            Assert.All([rows[0], rows[2], rows[^3], rows[^1]], line => Assert.Equal(divider, line, StringComparer.Ordinal));
            return rows[3..^3];
        }

        static bool Row(string line, string kernel) => line.StartsWith(kernel + " ", StringComparison.Ordinal);

        static long Dispatches(string[] rows, string kernel) {
            string[] cells = Assert.Single(rows, line => Row(line, kernel))
                .Split(' ', StringSplitOptions.RemoveEmptyEntries);
            Assert.Equal(6, cells.Length);
            Assert.True(long.TryParse(cells[2], NumberStyles.AllowThousands, CultureInfo.InvariantCulture, out long dispatches) && dispatches > 0,
                $"No completed Metal dispatches for {string.Join(' ', cells)}.");
            return dispatches;
        }
    }

    private static string Diagnostic(string path) {
        try {
            return File.ReadAllText(path);
        } catch (Exception error) when (error is IOException or UnauthorizedAccessException) {
            return error.ToString();
        }
    }

    // --- [PROCESSES]

    private static ProcessStartInfo StartInfo(string file, IEnumerable<string> args, string directory)
        => new(file, args) {
            WorkingDirectory = directory,
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };

    private static ProcessStartInfo Isolated(string executable, string[] arguments, string home, DirectoryInfo source) {
        string scratch = Parent(home);
        ProcessStartInfo start = StartInfo("/usr/bin/sandbox-exec", [
            "-p", """
                (version 1)
                (allow default)
                (deny file-write* (subpath (param "owner")) (subpath (param "source")))
                (allow file-write* (subpath (param "scratch")))
                (deny mach-lookup (global-name "com.apple.cfprefsd.agent") (global-name "com.apple.cfprefsd.daemon"))
                (deny process-exec (literal "/usr/bin/osascript"))
                """, "-D", $"owner={RhinoProfile.OwnerHome}", "-D", $"source={source.FullName}", "-D", $"scratch={scratch}",
            executable, .. arguments,
        ], home);
        toSeq(start.Environment.Keys.Where(static name => name switch {
            RhinoProfile.SourceVariable or "RHINO_PACKAGE_DIRS" or "DARKROOM_RENDER_QUEUE" or "DOTNET_CLI_HOME"
                or "NUGET_HTTP_CACHE_PATH" or "NUGET_PACKAGES" or "NUGET_PLUGINS_CACHE_PATH" or "NUGET_SCRATCH" => true,
            Scene.CyclesProfiling => !Scene.ProfileRequested,
            _ => name.StartsWith("XDG_", StringComparison.Ordinal) && name.EndsWith("_HOME", StringComparison.Ordinal),
        })).Strict().Iter(name => start.Environment.Remove(name));
        start.Environment["HOME"] = home;
        start.Environment["CFFIXED_USER_HOME"] = home;
        start.Environment["TMPDIR"] = scratch;
        return start;
    }

    private static async Task<string> CheckedAsync(ProcessStartInfo start, CancellationToken cancellation, (string Report, Func<int, string, string, Task<string>> Read)? host = null) {
        using Process process = Process.Start(start) ?? throw new InvalidOperationException($"Could not start {start.FileName}");
        Task<string> stdout = process.StandardOutput.ReadToEndAsync(cancellation);
        Task<string> stderr = process.StandardError.ReadToEndAsync(cancellation);
        try {
            await (host is { } run ? ObserveAsync(process, run.Report, cancellation) : process.WaitForExitAsync(cancellation)).ConfigureAwait(false);
            string output = await stdout.ConfigureAwait(false);
            string errors = await stderr.ConfigureAwait(false);
            Assert.True(process.ExitCode is 0,
                string.Create(CultureInfo.InvariantCulture, $"{start.FileName} {string.Join(' ', start.ArgumentList)} exited {process.ExitCode}"));
            return host is { } result ? await result.Read(process.Id, output, errors).ConfigureAwait(false) : output;
        } catch (Exception error) {
            await StopAsync(process).ConfigureAwait(false);
            if (error is OperationCanceledException && host is null)
                throw;
            string? output = stdout.IsCompletedSuccessfully ? await stdout.ConfigureAwait(false) : null;
            string? errors = stderr.IsCompletedSuccessfully ? await stderr.ConfigureAwait(false) : null;
            throw new InvalidOperationException($"{error.Message}\n{output}\n{errors}", error);
        }
    }

    private static Task StopAsync(Process process) {
        try {
            if (!process.HasExited)
                process.Kill(entireProcessTree: true);
        } catch (InvalidOperationException) when (process.HasExited) {
        }

        return process.WaitForExitAsync(CancellationToken.None);
    }
}
