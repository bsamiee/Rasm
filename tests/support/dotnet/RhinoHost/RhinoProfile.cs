using System.Collections.Generic;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RhinoProfile {
    internal const string SourceVariable = "HOST_APPLICATION_SUPPORT";

    private static readonly string[] s_registration = ["License Manager", "keypairs"];
    private static readonly EnumerationOptions s_folder = new() { AttributesToSkip = FileAttributes.ReparsePoint, IgnoreInaccessible = false };
    private static readonly EnumerationOptions s_tree = new() { AttributesToSkip = FileAttributes.ReparsePoint, IgnoreInaccessible = false, RecurseSubdirectories = true };

    internal static string OwnerHome => Environment.GetEnvironmentVariable("HOST_USER_HOME") ?? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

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
}
