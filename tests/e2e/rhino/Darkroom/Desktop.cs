using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text.Json.Serialization.Metadata;
using System.Text.Json;
using System.Threading.Channels;
using Rasm.RhinoCommon.Host;
using Rasm.Sqlite;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Xunit;

namespace Darkroom.Installed.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class Desktop : IDisposable {
    private static readonly StoreCodec<JsonElement> s_record = (JsonTypeInfo<JsonElement>)JsonSerializerOptions.Default.GetTypeInfo(typeof(JsonElement));
    private static readonly string s_application = Configured("RhinoApplication");
    private static readonly Version s_sdkBuild = Version.Parse(Configured("RhinoSdkBuild"));
    private static readonly string s_hostFamily = string.Create(CultureInfo.InvariantCulture, $"{s_sdkBuild.Major}.0");
    private static readonly string[] s_plugIns = ["Arches", "Darkroom"];
    private readonly DirectoryInfo _scratch = Directory.CreateTempSubdirectory("darkroom-");

    public Desktop() {
        try {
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
        } catch {
            _scratch.Delete(recursive: true);
            throw;
        }
    }

    public string Root => _scratch.FullName;
    public static string Workspace => Configured("RepositoryRoot");
    public static string FrameArtifacts => Configured(nameof(FrameArtifacts));

    private static string Configured(string key) => AppContext.GetData(key) as string ?? throw new InvalidOperationException($"Missing test runtime setting {key}");

    private static string Parent(string path) => Path.GetDirectoryName(path) ?? throw new InvalidOperationException($"Expected a parent folder for {path}");

    // --- [INSTALLATION]

    private static async Task<string[]> InstallAsync(string home, string support, DirectoryInfo source, Version hostBuild, CancellationToken cancellation) {
        string yak = Path.Combine(s_application, "Contents", "Resources", "bin", "yak");
        string packages = Path.Combine(support, "McNeel", "Rhinoceros", "packages", s_hostFamily);
        return await s_plugIns.ToAsyncEnumerable().Select(async (name, token) => {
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
        IOrderedEnumerable<IGrouping<Version, (string Path, Version Version)>> releases = Directory.GetFiles(folder, "*-rh*-mac.yak", SearchOption.AllDirectories)
            .Select(static path => {
                string release = Path.GetFileNameWithoutExtension(path).Split('-')[^2][2..];
                Version version = Version.Parse(release.Contains('_', StringComparison.Ordinal) ? release.Replace('_', '.') : $"{release}.0");
                return (Path: path, Version: version);
            })
            .Where(archive => archive.Version.Major == hostBuild.Major && archive.Version <= hostBuild)
            .GroupBy(static archive => archive.Version)
            .OrderByDescending(static release => release.Key);
        return Assert.Single(releases.FirstOrDefault() ?? throw new InvalidDataException($"No {name} Yak archive in {folder} supports Rhino {hostBuild} on macOS.")).Path;
    }

    private static void VerifyInstall(string name, string archive, string installed) {
        string published = Path.Combine(Configured("PublishedArtifacts"), name, Configured("ArtifactConfiguration"));
        using ZipArchive package = ZipFile.OpenRead(archive);
        ZipArchiveEntry[] entries = [.. package.Entries.Where(static entry => entry.Name.Length > 0).OrderBy(static entry => entry.FullName, StringComparer.Ordinal)];
        string[] files = [.. entries.Select(static entry => entry.FullName)];
        Assert.All([published, installed], location => Assert.Equal(files, Directory.EnumerateFiles(location, "*", SearchOption.AllDirectories)
            .Select(path => Path.GetRelativePath(location, path)).Order(StringComparer.Ordinal), StringComparer.Ordinal));
        Assert.All(entries, entry => {
            using Stream contents = entry.Open();
            string digest = Convert.ToHexString(SHA256.HashData(contents));
            Assert.All<string>(entry.FullName is "manifest.yml" ? [installed] : [installed, published], root => {
                string path = Path.Combine(root, entry.FullName);
                string found = Digest(path);
                Assert.True(string.Equals(digest, found, StringComparison.Ordinal), $"{archive} SHA-256 {digest} differs from {path} SHA-256 {found}");
            });
        });
    }

    internal static string Digest(string path) {
        using FileStream file = File.OpenRead(path);
        return Convert.ToHexString(SHA256.HashData(file));
    }

    // --- [RUNS]

    public async Task<string> RenderAsync(string mode, string? job, CancellationToken cancellation) {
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
        (string first, string second) = mode switch { "frozen" => (shells[1], shells[0]), _ => (shells[0], shells[1]) };
        string held = Path.Combine(home, "deferred");
        Directory.Move(Parent(second), held);
        string script = Path.Combine(Root, "RunScene.cs");
        ProcessStartInfo start = Isolated(Path.Combine(contents, "MacOS", Required("CFBundleExecutable")), [
            "-batchmode", "-nosplash", "-runscript", $"_-ScriptEditor _Run \"{script}\"",
        ], home, source);
        start.Environment["RHINOCODE_BLOCK_INTERNET"] = bool.TrueString;
        start.Environment["DARKROOM_TEST_ROOT"] = Root;
        start.Environment["DARKROOM_TEST_MODE"] = mode;
        start.Environment["DARKROOM_TEST_SDK_BUILD"] = s_sdkBuild.ToString();
        start.Environment["DARKROOM_TEST_FIRST_SHELL"] = first;
        start.Environment["DARKROOM_TEST_SECOND_SHELL"] = second;
        start.Environment["DARKROOM_TEST_DEFERRED"] = held;
        Optional(job).Iter(path => start.Environment["DARKROOM_RENDER_JOB"] = path);

        using Process host = Process.Start(start) ?? throw new InvalidOperationException("Rhino did not start.");
        Task<string> stdout = host.StandardOutput.ReadToEndAsync(CancellationToken.None);
        Task<string> stderr = host.StandardError.ReadToEndAsync(CancellationToken.None);
        string report = Path.Combine(Root, $"{mode}.report");
        string hostReceipt = Path.Combine(Root, $"{mode}.host");
        try {
            _ = await ObserveAsync(() => CommandReceipt(report), host, cancellation).ConfigureAwait(false);
            string[] receipt = await File.ReadAllLinesAsync(hostReceipt, cancellation).ConfigureAwait(false);
            Assert.Equal(host.Id, int.Parse(receipt[0], CultureInfo.InvariantCulture));
            string store = receipt[1];
            Assert.True(Scene.DirectoryUnder(support, store), $"Queue store escaped the scratch profile at {store}");
            Assert.Equal(Scene.QueueStore, Path.GetFileName(store));

            string timing = await ObserveAsync(() => {
                _ = CommandReceipt(report);
                return new SqliteAddress(FilePath.From(store).ToOption())
                    .Use(IO.lift(TimeProvider.System.GetCurrentInstant),
                        static queue => queue.Run(Work.Inspect("renders", s_record, s_record, new WorkFilter(Status: Some(WorkStatus.Completed)))))
                    .RunSafe()
                    .ToOption()
                    .Bind(static items => items.Head)
                    .Bind(static item => item.Checkpoint)
                    .Match<string?>(
                        Some: static progress => {
                            JsonElement take = Assert.Single(progress.GetProperty("Batch").GetProperty("Takes").EnumerateArray());
                            JsonElement[] receipts = [.. take.GetProperty("Receipts").EnumerateArray()];
                            Assert.Equal(Scene.FrameCount, receipts.Length);
                            Assert.Equal(Scene.FrameCount - 1, receipts[^1].GetProperty("Number").GetInt32());
                            return $"[{string.Join(',', receipts.Select(static receipt => receipt.GetProperty("Timing").GetRawText()))}]";
                        },
                        None: static () => null);
            }, host, cancellation).ConfigureAwait(false);
            Guid[] sessions = [.. Directory.GetFiles(Root, mode + ".*.session").Order(StringComparer.Ordinal).Select(static path => Guid.Parse(File.ReadAllText(path)))];
            Assert.Equal(Scene.FrameCount, sessions.Length);
            Assert.Equal(sessions.Length, sessions.Distinct().Count());
            Assert.DoesNotContain(Guid.Empty, sessions);
            await (job is null ? File.WriteAllTextAsync(Path.Combine(Root, $"{mode}.quit"), contents: "quit", cancellation) : Task.CompletedTask).ConfigureAwait(false);
            _ = await ObserveAsync(() => {
                string? command = CommandReceipt(report);
                return host.HasExited ? command : null;
            }, host, cancellation).ConfigureAwait(false);
            Assert.Equal(0, host.ExitCode);
            string errors = await stderr.WaitAsync(cancellation).ConfigureAwait(false);
            string[] conflicts = [.. errors.Split('\n').Where(static line => line.Contains(" is implemented in both ", StringComparison.Ordinal)
                && line.Contains("librasm-rhino.dylib", StringComparison.Ordinal))];
            Assert.Empty(conflicts);
            Assert.False(Directory.Exists(Path.Combine(home, "McNeel")), $"Rhino used a relative application data path in {home}");
            string render = Scene.ProfileRequested
                ? ProfileReceipts(mode, await stdout.WaitAsync(cancellation).ConfigureAwait(false), sessions, job is null)
                : $"{mode} frame durations {timing}";
            string run = $"{string.Join(Environment.NewLine, receipt.Skip(2))}\n{mode} saved render sessions {string.Join(", ", sessions)}\n{render}";
            return job is not null
                ? run
                : $"{run}\n{mode} viewport display technology {await File.ReadAllTextAsync(Path.Combine(Root, mode + ".viewport"), cancellation).ConfigureAwait(false)}";
        } catch (Exception error) {
            await StopAsync(host).ConfigureAwait(false);
            string? outText = stdout.IsCompletedSuccessfully ? await stdout.ConfigureAwait(false) : null;
            string? errText = stderr.IsCompletedSuccessfully ? await stderr.ConfigureAwait(false) : null;
            string? queue = Diagnostic(hostReceipt)?.Split('\n') is [_, var path, ..] && Scene.DirectoryUnder(support, path)
                ? $"Queue store {path} exists: {File.Exists(path)}"
                : null;
            throw new InvalidOperationException($"{mode} Rhino run failed.\n{error.Message}\n{Diagnostic(report)}\n{queue}\n{outText}\n{errText}", error);
        }
    }

    private async Task<string> ObserveAsync(Func<string?> observed, Process host, CancellationToken cancellation) {
        Channel<Unit> changed = Channel.CreateBounded<Unit>(new BoundedChannelOptions(1) { SingleReader = true, FullMode = BoundedChannelFullMode.DropWrite });
        using FileSystemWatcher files = new(Root) { IncludeSubdirectories = true };
        files.Created += Changed;
        files.Changed += Changed;
        files.Renamed += Changed;
        files.Error += (_, args) => changed.Writer.TryComplete(args.GetException());
        files.EnableRaisingEvents = true;
        host.Exited += Changed;
        try {
            host.EnableRaisingEvents = true;
            return await changed.Reader.ReadAllAsync(cancellation).Prepend(unit).Select(_ => Read(host.HasExited))
                .OfType<string>().FirstAsync(cancellation).ConfigureAwait(false);
        } finally {
            host.Exited -= Changed;
        }

        string? Read(bool exited) {
            try {
                return observed() ?? (exited ? throw new InvalidOperationException("Rhino exited before publishing its receipt.") : null);
            } catch (IOException) when (!exited) {
                return null;
            }
        }

        void Changed(object? _, EventArgs __) => changed.Writer.TryWrite(unit);
    }

    // --- [RECEIPTS]

    private static string ProfileReceipts(string mode, string output, Guid[] sessions, bool seed) {
        const string Camera = "integrator_init_from_camera";
        const string Intersection = "integrator_intersect_closest";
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
            $"{mode} Rhino Render Cycles Metal on {device}: {tables.Length} path-tracing queues, {sessions.Length} completed/saved frames{(seed ? " plus seed" : "")}; "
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

    private static string? CommandReceipt(string path) {
        string? report = ReadText(path);
        if (report is not null)
            Assert.StartsWith(Scene.SuccessReceipt, report, StringComparison.Ordinal);
        return report;
    }

    private static string? ReadText(string path) {
        try {
            using StreamReader file = new(new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete));
            return file.ReadToEnd();
        } catch (FileNotFoundException) {
            return null;
        } catch (DirectoryNotFoundException) {
            return null;
        }
    }

    private static string? Diagnostic(string path) {
        try {
            return ReadText(path);
        } catch (IOException error) {
            return error.ToString();
        } catch (UnauthorizedAccessException error) {
            return error.ToString();
        }
    }

    // --- [PROCESSES]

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
            RhinoProfile.SourceVariable or "DARKROOM_RENDER_JOB" or "DARKROOM_RENDER_PARENT" or "DOTNET_CLI_HOME"
                or "NUGET_HTTP_CACHE_PATH" or "NUGET_PACKAGES" or "NUGET_PLUGINS_CACHE_PATH" or "NUGET_SCRATCH" => true,
            Scene.CyclesProfiling => !Scene.ProfileRequested,
            _ => name.StartsWith("XDG_", StringComparison.Ordinal) && name.EndsWith("_HOME", StringComparison.Ordinal),
        })).Strict().Iter(name => start.Environment.Remove(name));
        start.Environment["HOME"] = home;
        start.Environment["CFFIXED_USER_HOME"] = home;
        start.Environment["TMPDIR"] = scratch;
        return start;
    }

    internal static ProcessStartInfo StartInfo(string file, IEnumerable<string> args, string directory)
        => new(file, args) {
            WorkingDirectory = directory,
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };

    internal static async Task<string> CheckedAsync(ProcessStartInfo start, CancellationToken cancellation) {
        using Process process = Process.Start(start) ?? throw new InvalidOperationException($"Could not start {start.FileName}");
        Task<string> stdout = process.StandardOutput.ReadToEndAsync(CancellationToken.None);
        Task<string> stderr = process.StandardError.ReadToEndAsync(CancellationToken.None);
        try {
            await process.WaitForExitAsync(cancellation).ConfigureAwait(false);
        } catch (OperationCanceledException) {
            await StopAsync(process).ConfigureAwait(false);
            throw;
        }

        string output = await stdout.ConfigureAwait(false);
        string error = await stderr.ConfigureAwait(false);
        Assert.True(process.ExitCode is 0,
            string.Create(CultureInfo.InvariantCulture, $"{start.FileName} {string.Join(' ', start.ArgumentList)} exited {process.ExitCode}\n{output}\n{error}"));
        return output;
    }

    private static Task StopAsync(Process process) {
        try {
            if (!process.HasExited)
                process.Kill(entireProcessTree: true);
        } catch (InvalidOperationException) when (process.HasExited) {
        }

        return process.WaitForExitAsync(CancellationToken.None);
    }

    // --- [CLEANUP]

    public void Dispose() => _scratch.Delete(recursive: true);
}
