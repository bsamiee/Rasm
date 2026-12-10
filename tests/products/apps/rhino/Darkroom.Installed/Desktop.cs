using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text.Json;
using System.Threading.Channels;
using Rasm.Testing.Rhino;
using Xunit;

namespace Darkroom.Installed.Tests;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Desktop : IDisposable {

    // --- [PROFILE]

    private const string ReportName = "QueueProgress.json";
    private const string Profile = """
        (version 1)
        (allow default)
        (deny file-write* (subpath (param "owner")))
        (allow file-write* (subpath (param "scratch")))
        (deny mach-lookup (global-name "com.apple.cfprefsd.agent") (global-name "com.apple.cfprefsd.daemon"))
        (deny process-exec (literal "/usr/bin/osascript"))
        """;
    private static readonly string s_application = Configured("RhinoApplication");
    private static readonly Version s_sdkBuild = Version.Parse(Configured("RhinoSdkBuild"));
    private static readonly string s_hostFamily = string.Create(CultureInfo.InvariantCulture, $"{s_sdkBuild.Major}.0");
    private readonly DirectoryInfo _scratch = Directory.CreateTempSubdirectory("rasm-darkroom-");

    public Desktop() {
        try {
            string fixture = Path.Combine(Root, Path.GetFileName(typeof(Scene).Assembly.Location));
            File.Copy(typeof(Scene).Assembly.Location, fixture);
            File.WriteAllText(Path.Combine(Root, "RunScene.cs"), $$"""
                // #! csharp
                using System;
                using System.IO;
                using System.Reflection;
                try {
                    var assembly = Assembly.LoadFrom({{JsonSerializer.Serialize(fixture)}});
                    var entry = assembly.GetType("{{typeof(Scene).FullName}}", true).GetMethod("{{nameof(Scene.Start)}}");
                    ((Action)entry.CreateDelegate(typeof(Action)))();
                } catch (Exception error) {
                    var root = Environment.GetEnvironmentVariable("RASM_DARKROOM_TEST_ROOT");
                    var mode = Environment.GetEnvironmentVariable("RASM_DARKROOM_TEST_MODE");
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

    private static async Task<string[]> InstallAsync(string home, string support, Version hostBuild, CancellationToken cancellation) {
        Directory.CreateDirectory(support);
        string owner = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        string profile = Path.Combine("McNeel", "Rhinoceros", s_hostFamily);
        string[] seeds = [Path.Combine("McNeel", "RegInfo.json"), Path.Combine(profile, "License Manager"), Path.Combine(profile, "keypairs")];
        foreach (string relative in seeds.Select(seed => Path.Combine(owner, seed))
                     .SelectMany(static source => File.Exists(source) ? [source] : Directory.Exists(source) ? Directory.EnumerateFiles(source, "*", SearchOption.AllDirectories) : [])) {
            string target = Path.Combine(support, Path.GetRelativePath(owner, relative));
            Directory.CreateDirectory(Parent(target));
            File.Copy(relative, target);
        }

        string yak = Path.Combine(s_application, "Contents", "Resources", "bin", "yak");
        string packages = Path.Combine(support, "McNeel", "Rhinoceros", "packages", s_hostFamily);
        List<string> shells = [];
        foreach (string name in new[] { "Arches", "Darkroom" }) {
            string archive = Distribution(name, hostBuild);
            string local = Path.Combine(home, Path.GetFileName(archive));
            File.Copy(archive, local);
            _ = await CheckedAsync(Isolated(yak, ["install", Path.GetFileName(local)], home), cancellation).ConfigureAwait(false);
            string shell = Assert.Single(Directory.GetFiles(packages, name + ".rhp", SearchOption.AllDirectories));
            VerifyInstall(name, local, Parent(shell));
            shells.Add(shell);
        }
        return [.. shells];
    }

    private static void VerifyInstall(string name, string archive, string installed) {
        string published = Path.Combine(Configured("PublishedArtifacts"), name, Configured("ArtifactConfiguration"));
        using ZipArchive package = ZipFile.OpenRead(archive);
        ZipArchiveEntry[] entries = [.. package.Entries.Where(static entry => entry.Name.Length > 0).OrderBy(static entry => entry.FullName, StringComparer.Ordinal)];
        string[] files = [.. entries.Select(static entry => entry.FullName)];
        foreach (string location in new[] { published, installed }) {
            Assert.Equal(files, Directory.EnumerateFiles(location, "*", SearchOption.AllDirectories)
                .Select(path => Path.GetRelativePath(location, path)).Order(StringComparer.Ordinal), StringComparer.Ordinal);
        }
        foreach (ZipArchiveEntry entry in entries) {
            using Stream contents = entry.Open();
            string digest = Convert.ToHexString(SHA256.HashData(contents));
            VerifyAsset(Path.Combine(installed, entry.FullName), digest);
            if (entry.FullName is not "manifest.yml")
                VerifyAsset(Path.Combine(published, entry.FullName), digest);
        }

        void VerifyAsset(string path, string digest) {
            using FileStream file = File.OpenRead(path);
            string found = Convert.ToHexString(SHA256.HashData(file));
            Assert.True(string.Equals(digest, found, StringComparison.Ordinal), $"{archive} SHA-256 {digest} differs from {path} SHA-256 {found}");
        }
    }

    public void Dispose() => _scratch.Delete(recursive: true);

    // --- [RUNS]

    public async Task<string> RenderAsync(string mode, string? job, CancellationToken cancellation) {
        ProcessStartInfo plist = StartInfo("/usr/bin/plutil", ["-extract", "CFBundleVersion", "raw", "-o", "-", Path.Combine(s_application, "Contents", "Info.plist")], Root);
        Version hostBuild = Version.Parse((await CheckedAsync(plist, cancellation).ConfigureAwait(false)).Trim());
        Assert.True(hostBuild.Major == s_sdkBuild.Major && hostBuild >= s_sdkBuild,
            string.Create(CultureInfo.InvariantCulture, $"Rhino {hostBuild} at {s_application} is incompatible with RhinoCommon {s_sdkBuild}. Tests require Rhino {s_sdkBuild.Major} at or above {s_sdkBuild}."));
        string home = Directory.CreateDirectory(Path.Combine(Root, mode + "-home")).FullName;
        string support = Path.Combine(home, "Library", "Application Support");
        string[] shells = await InstallAsync(home, support, hostBuild, cancellation).ConfigureAwait(false);
        (string first, string second) = mode switch { "frozen" => (shells[1], shells[0]), _ => (shells[0], shells[1]) };
        string held = Path.Combine(home, "deferred");
        Directory.Move(Parent(second), held);
        string script = Path.Combine(Root, "RunScene.cs");
        using RhinoLease lease = new(s_application);
        ProcessStartInfo start = Isolated(lease.Executable, [
            "-nosplash", $"-runscript=_-ScriptEditor _Run \"{script}\"",
        ], home);
        start.Environment["RASM_DARKROOM_TEST_ROOT"] = Root;
        start.Environment["RASM_DARKROOM_TEST_MODE"] = mode;
        start.Environment["RASM_DARKROOM_TEST_SDK_BUILD"] = s_sdkBuild.ToString();
        start.Environment["RASM_DARKROOM_TEST_FIRST_SHELL"] = first;
        start.Environment["RASM_DARKROOM_TEST_SECOND_SHELL"] = second;
        start.Environment["RASM_DARKROOM_TEST_DEFERRED"] = held;
        bool profiling = Scene.ProfileRequested;
        if (!profiling)
            start.Environment.Remove(Scene.CyclesProfiling);
        if (job is null)
            start.Environment.Remove("DARKROOM_RENDER_JOB");
        else
            start.Environment["DARKROOM_RENDER_JOB"] = job;
        start.Environment.Remove("DARKROOM_RENDER_PARENT");

        using Process host = Process.Start(start) ?? throw new InvalidOperationException("Rhino did not start.");
        Task exited = host.WaitForExitAsync(CancellationToken.None);
        Task<string> stdout = host.StandardOutput.ReadToEndAsync(CancellationToken.None);
        Task<string> stderr = host.StandardError.ReadToEndAsync(CancellationToken.None);
        string? progress = null;
        try {
            string report = Path.Combine(Root, $"{mode}.report");
            _ = await ObserveAsync(() => CommandReceipt(report), host, cancellation).ConfigureAwait(false);
            string[] receipt = await File.ReadAllLinesAsync(Path.Combine(Root, $"{mode}.host"), cancellation).ConfigureAwait(false);
            Assert.Equal(host.Id, int.Parse(receipt[0], CultureInfo.InvariantCulture));
            progress = receipt[1];
            string relative = Path.GetRelativePath(support, progress);
            Assert.False(relative.StartsWith("..", StringComparison.Ordinal) || Path.IsPathRooted(relative), $"Queue progress escaped the scratch profile at {progress}");
            Assert.Equal(ReportName, Path.GetFileName(progress));

            string timing = await ObserveAsync(() => {
                _ = CommandReceipt(report);
                return InspectProgress(progress, job);
            }, host, cancellation).ConfigureAwait(false);
            Guid[] sessions = [.. Directory.GetFiles(Root, mode + ".*.session").Order(StringComparer.Ordinal).Select(static path => Guid.Parse(File.ReadAllText(path)))];
            Assert.Equal(5, sessions.Length);
            Assert.Equal(sessions.Length, sessions.Distinct().Count());
            Assert.DoesNotContain(Guid.Empty, sessions);
            if (job is null)
                await File.WriteAllTextAsync(Path.Combine(Root, $"{mode}.quit"), contents: "quit", cancellation).ConfigureAwait(false);
            _ = await ObserveAsync(() => {
                string? command = CommandReceipt(report);
                return host.HasExited ? command : null;
            }, host, cancellation).ConfigureAwait(false);
            await exited.WaitAsync(cancellation).ConfigureAwait(false);
            Assert.Equal(0, host.ExitCode);
            string errors = await stderr.WaitAsync(TimeSpan.FromSeconds(10), TimeProvider.System, cancellation).ConfigureAwait(false);
            string[] conflicts = [.. errors.Split('\n').Where(static line => line.Contains(" is implemented in both ", StringComparison.Ordinal)
                && line.Contains("librasm-rhino.dylib", StringComparison.Ordinal))];
            Assert.Empty(conflicts);
            Assert.False(Directory.Exists(Path.Combine(home, "McNeel")), $"Rhino used a relative application data path in {home}");
            string run = $"{string.Join(Environment.NewLine, receipt.Skip(2))}\n{mode} saved render sessions {string.Join(", ", sessions)}";
            string render = profiling
                ? ProfileReceipts(mode, await stdout.WaitAsync(cancellation).ConfigureAwait(false), sessions, job is null)
                : $"{mode} frame durations {timing}";
            run += "\n" + render;
            if (job is not null)
                return run;
            string viewport = await File.ReadAllTextAsync(Path.Combine(Root, mode + ".viewport"), cancellation).ConfigureAwait(false);
            return $"{run}\n{mode} viewport display technology {viewport}";
        } catch (Exception error) {
            await StopAsync(host).ConfigureAwait(false);
            string? outText = stdout.IsCompletedSuccessfully ? await stdout.ConfigureAwait(false) : null;
            string? errText = stderr.IsCompletedSuccessfully ? await stderr.ConfigureAwait(false) : null;
            string? queue = progress is null ? null : Diagnostic(progress);
            string? report = Diagnostic(Path.Combine(Root, $"{mode}.report"));
            throw new InvalidOperationException($"{mode} Rhino run failed.\n{error.Message}\n{report}\n{queue}\n{outText}\n{errText}", error);
        }
    }

    private static string ProfileReceipts(string mode, string output, Guid[] sessions, bool seed) {
        const string Camera = "integrator_init_from_camera";
        const string Intersection = "integrator_intersect_closest";
        string[] expected = [.. seed ? new[] { Scene.CyclesSeed } : [], .. sessions.Select(static session => session.ToString("D", CultureInfo.InvariantCulture))];
        (string device, string render) = Scene.ReadDeviceReceipt(output);
        string[] closed = [.. render.Split('\n', StringSplitOptions.TrimEntries)
            .Where(static line => line.StartsWith(Scene.CyclesReceiptPrefix, StringComparison.Ordinal))
            .Select(static line => line[Scene.CyclesReceiptPrefix.Length..])];
        Assert.Equal(expected, closed, StringComparer.Ordinal);
        string[][] tables = [.. render.Split("\nMetal dispatch stats:", StringSplitOptions.None).Skip(1)
            .Select(Kernels)
            .Where(static rows => rows.Any(static row => Row(row, Camera)))];
        Assert.Equal(closed.Length, tables.Length);
        (long Camera, long Intersection)[] dispatches = [.. tables.Select(static rows => (Dispatches(rows, Camera), Dispatches(rows, Intersection)))];
        return string.Create(CultureInfo.InvariantCulture, $"{mode} Rhino Render Cycles Metal on {device}: {tables.Length} path-tracing queues, {sessions.Length} completed/saved frames{(seed ? " plus seed" : "")}; process totals: {dispatches.Sum(static row => row.Camera)} camera and {dispatches.Sum(static row => row.Intersection)} closest-hit dispatches");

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

    private async Task<string> ObserveAsync(Func<string?> observed, Process host, CancellationToken cancellation) {
        Channel<bool> changed = Channel.CreateBounded<bool>(1);
        using FileSystemWatcher files = new(Root) { IncludeSubdirectories = true };
        files.Created += Changed;
        files.Changed += Changed;
        files.Renamed += Changed;
        files.Error += (_, args) => changed.Writer.TryComplete(args.GetException());
        files.EnableRaisingEvents = true;
        using CancellationTokenSource stopped = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        Task exited = host.WaitForExitAsync(stopped.Token);
        IOException? transient = null;
        while (true) {
            string? answer = Read();
            if (answer is not null) {
                await stopped.CancelAsync().ConfigureAwait(false);
                return answer;
            }
            Task<bool> eventReceived = changed.Reader.ReadAsync(stopped.Token).AsTask();
            if (await Task.WhenAny(eventReceived, exited).ConfigureAwait(false) == exited) {
                await exited.ConfigureAwait(false);
                await stopped.CancelAsync().ConfigureAwait(false);
                return Read() ?? throw new InvalidOperationException("Rhino exited before publishing its receipt.", transient);
            }
            _ = await eventReceived.ConfigureAwait(false);
        }

        string? Read() {
            try {
                string? value = observed();
                if (value is not null)
                    transient = null;
                return value;
            } catch (IOException error) {
                transient = error;
                return null;
            }
        }

        void Changed(object _, FileSystemEventArgs __) => changed.Writer.TryWrite(item: true);
    }

    private static string? CommandReceipt(string path) {
        string? report = ReadText(path);
        if (report is not null)
            Assert.StartsWith("Success\n", report, StringComparison.Ordinal);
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

    private static string? InspectProgress(string path, string? job) {
        if (ReadText(path) is not { } contents)
            return null;
        using JsonDocument progress = JsonDocument.Parse(contents);
        JsonElement record = progress.RootElement;
        if (!record.TryGetProperty("Ended", out JsonElement ended) || ended.ValueKind is JsonValueKind.Null)
            return null;
        Assert.Equal("succeeded", ended.GetString());
        Assert.Equal(job, record.TryGetProperty("Job", out JsonElement savedJob) ? savedJob.GetString() : null);
        JsonElement entry = Assert.Single(record.GetProperty("Entries").EnumerateArray());
        Assert.Equal(4, entry.GetProperty("Last").GetInt32());
        JsonElement times = entry.GetProperty("Times");
        Assert.Equal(5, times.GetArrayLength());
        return times.GetRawText();
    }

    // --- [PROCESSES]

    private static ProcessStartInfo Isolated(string executable, string[] arguments, string home) {
        ProcessStartInfo start = StartInfo("/usr/bin/sandbox-exec", [
            "-p", Profile, "-D", $"owner={Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)}", "-D", $"scratch={Parent(home)}",
            executable, .. arguments,
        ], home);
        foreach (string variable in start.Environment.Keys.Where(static name => name.StartsWith("XDG_", StringComparison.Ordinal) && name.EndsWith("_HOME", StringComparison.Ordinal)).ToArray())
            start.Environment.Remove(variable);
        start.Environment["HOME"] = home;
        start.Environment["CFFIXED_USER_HOME"] = home;
        return start;
    }

    private static string Distribution(string name, Version hostBuild) {
        string folder = Path.Combine(Workspace, ".artifacts", "dotnet", "yak", name);
        IOrderedEnumerable<IGrouping<Version, (string Path, Version Version)>> releases = Directory.GetFiles(folder, "*-rh*-mac.yak")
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

    private static string Configured(string key) =>
        AppContext.GetData(key) as string ?? throw new InvalidOperationException($"Missing test runtime setting {key}");

    private static string Parent(string path) =>
        Path.GetDirectoryName(path) ?? throw new InvalidOperationException($"Expected a parent folder for {path}");

    internal static ProcessStartInfo StartInfo(string file, IEnumerable<string> args, string directory) {
        ProcessStartInfo start = new(file) {
            WorkingDirectory = directory,
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        foreach (string arg in args)
            start.ArgumentList.Add(arg);
        return start;
    }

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
        Assert.True(process.ExitCode is 0, string.Create(CultureInfo.InvariantCulture, $"{start.FileName} {string.Join(' ', start.ArgumentList)} exited {process.ExitCode}\n{output}\n{error}"));
        return output;
    }

    private static async Task StopAsync(Process process) {
        try {
            if (!process.HasExited)
                process.Kill(entireProcessTree: true);
        } catch (InvalidOperationException) when (process.HasExited) {
        }
        using CancellationTokenSource deadline = new(TimeSpan.FromSeconds(10));
        await process.WaitForExitAsync(deadline.Token).ConfigureAwait(false);
    }
}
