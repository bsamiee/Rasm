using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class RhinoProfile {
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

    internal const string SourceVariable = "HOST_APPLICATION_SUPPORT";

    private static readonly string[] s_registration = ["License Manager", "keypairs"];
    private static readonly EnumerationOptions s_folder = new() { AttributesToSkip = FileAttributes.ReparsePoint, IgnoreInaccessible = false };
    private static readonly EnumerationOptions s_tree = new() { AttributesToSkip = FileAttributes.ReparsePoint, IgnoreInaccessible = false, RecurseSubdirectories = true };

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
        string support = (source ?? ApplicationSupport).FullName;
        DirectoryInfo vendor = new(Path.Join(support, "McNeel"));
        DirectoryInfo release = new(Path.Join(vendor.FullName, "Rhinoceros", new Version(major, 0).ToString()));
        IEnumerable<string> registration = vendor.Exists ? Directory.EnumerateFiles(vendor.FullName, "RegInfo.json", s_folder) : [];
        IEnumerable<string> licenses = release.Exists
            ? s_registration
                .SelectMany(name => Directory.EnumerateDirectories(release.FullName, name, s_folder))
                .SelectMany(static folder => Directory.EnumerateFiles(folder, "*", s_tree))
            : [];
        foreach (string file in registration.Concat(licenses)) {
            FileInfo copy = new(Path.Join(data.FullName, Path.GetRelativePath(support, file)));
            copy.Directory?.Create();
            File.Copy(file, copy.FullName);
        }
    }

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "getuid")]
    private static partial uint GetRealUserId();

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "getpwuid")]
    private static partial Account* GetAccount(uint user);
}
