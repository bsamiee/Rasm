using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class RhinoProfile {
    internal const string SourceVariable = "HOST_APPLICATION_SUPPORT";
    private static readonly string[] s_licenseDirectories = ["License Manager", "keypairs"];
    private static readonly EnumerationOptions s_licenseTree = new() {
        AttributesToSkip = FileAttributes.ReparsePoint,
        IgnoreInaccessible = false,
        RecurseSubdirectories = true,
    };

    internal static unsafe string OwnerHome {
        get {
            Account* account = GetAccount(GetRealUserId());
            string? home = account is null ? null : Marshal.PtrToStringUTF8(account->_home);
            return home is not null && Path.IsPathFullyQualified(home)
                ? home
                : throw new InvalidOperationException("Could not resolve the macOS account's home directory.");
        }
    }

    internal static DirectoryInfo ApplicationSupport
        => (Environment.GetEnvironmentVariable(SourceVariable) ?? Path.Join(OwnerHome, "Library", "Application Support")) switch {
            var path when Path.IsPathFullyQualified(path) => new(path),
            _ => throw new InvalidOperationException($"{SourceVariable} must name an absolute application support path."),
        };

    internal static void Seed(DirectoryInfo data, int major, DirectoryInfo? source = null) {
        DirectoryInfo vendor = new(Path.Join((source ?? ApplicationSupport).FullName, "McNeel"));
        Seq<string> files = toSeq(LicenseFiles(vendor.FullName, major)).Strict();
        _ = when(!files.IsEmpty, IO.lift(() => data.CreateSubdirectory(Path.GetRandomFileName())).Bind(stage =>
            IO.lift(() => {
                files.Iter(file => {
                    string target = Path.Join(stage.FullName, Path.GetRelativePath(vendor.FullName, file));
                    _ = Directory.CreateDirectory(Path.GetDirectoryName(target)!);
                    File.Copy(file, target);
                });
                Directory.Move(stage.FullName, Path.Join(data.FullName, vendor.Name));
            }).IfFail(publication => IO.lift(() => stage.Delete(recursive: true))
                .MapFail(cleanup => publication + cleanup)
                .Bind(_ => IO.fail<Unit>(publication))))).As().Run();
    }

    private static IEnumerable<string> LicenseFiles(string vendor, int major) {
        string registration = Path.Join(vendor, "RegInfo.json");
        string product = Path.Join(vendor, "Rhinoceros");
        string release = Path.Join(product, new Version(major, 0).ToString());
        bool hasVendor = LocalDirectory(vendor);
        IEnumerable<string> registrationFiles = hasVendor && Matches(registration, directory: false) ? [registration] : [];
        return hasVendor && LocalDirectory(product) && LocalDirectory(release)
            ? registrationFiles.Concat(s_licenseDirectories.Select(name => Path.Join(release, name)).Where(LocalDirectory)
                .SelectMany(static path => Directory.EnumerateFiles(path, "*", s_licenseTree)))
            : registrationFiles;

        static bool LocalDirectory(string path) => Matches(path, directory: true);

        static bool Matches(string path, bool directory) {
            try {
                FileAttributes attributes = File.GetAttributes(path);
                return !attributes.HasFlag(FileAttributes.ReparsePoint) && attributes.HasFlag(FileAttributes.Directory) == directory;
            } catch (IOException error) when (error is FileNotFoundException or DirectoryNotFoundException) {
                return false;
            }
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private readonly struct Account {
        internal readonly nint _name;
        internal readonly nint _password;
        internal readonly uint _user;
        internal readonly uint _group;
        internal readonly long _changed;
        internal readonly nint _class;
        internal readonly nint _fullName;
        internal readonly nint _home;
    }

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "getuid")]
    private static partial uint GetRealUserId();

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "getpwuid")]
    private static partial Account* GetAccount(uint user);
}
