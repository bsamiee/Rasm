namespace Rasm.RhinoCommon.Host;

internal static class RhinoProfile {
    private static readonly string[] s_licenseDirectories = ["License Manager", "keypairs"];
    private static readonly EnumerationOptions s_licenseTree = new() {
        AttributesToSkip = FileAttributes.ReparsePoint,
        IgnoreInaccessible = false,
        RecurseSubdirectories = true,
    };

    internal static void Seed(DirectoryInfo data, int major, DirectoryInfo? source = null) {
        string support = source?.FullName ?? Environment.GetEnvironmentVariable("HOST_APPLICATION_SUPPORT")
            ?? Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData, Environment.SpecialFolderOption.DoNotVerify);
        string owner = Path.IsPathFullyQualified(support) ? Path.GetFullPath(support)
            : throw new InvalidOperationException("Rhino profile seeding requires an absolute application support path.");
        LanguageExt.List.iter(LicenseFiles(owner, major), file => {
            FileInfo target = new(Path.Join(data.FullName, Path.GetRelativePath(owner, file)));
            target.Directory?.Create();
            File.Copy(file, target.FullName);
        });
    }

    private static IEnumerable<string> LicenseFiles(string owner, int major) {
        string vendor = Path.Join(owner, "McNeel");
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
                return (attributes & FileAttributes.ReparsePoint) == 0 && attributes.HasFlag(FileAttributes.Directory) == directory;
            } catch (IOException error) when (error is FileNotFoundException or DirectoryNotFoundException) {
                return false;
            }
        }
    }
}
