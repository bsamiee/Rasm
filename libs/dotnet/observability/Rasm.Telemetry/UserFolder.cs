using Microsoft.Extensions.Configuration;

namespace Rasm.Telemetry;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class UserFolder {

    // --- [ITEMS]

    private const string OutputSetting = "OUTPUT_DIR";

    public static readonly UserFolder Log = new(OutputSetting, static root => Path.Join(root, "log"), static name =>
        OperatingSystem.IsMacOS() ? Home("Library", "Logs", name)
        : OperatingSystem.IsWindows() ? Path.Join(Local, name, "Logs")
        : Path.Join(LinuxState, name));
    public static readonly UserFolder Image = Rendered("image");
    public static readonly UserFolder Video = Rendered("video");
    public static readonly UserFolder Audio = Rendered("audio");
    public static readonly UserFolder Cache = new("CACHE_DIR", identity, Cached);
    public static readonly UserFolder State = new("STATE_DIR", identity, static name => Path.Join(OperatingSystem.IsLinux() ? LinuxState : Local, name));
    public static readonly UserFolder Runtime = new("RUNTIME_DIR", identity, static name =>
        Path.Join(OperatingSystem.IsLinux() ? Based("XDG_RUNTIME_DIR", Path.Join(Path.GetTempPath(), Environment.UserName)) : Path.GetTempPath(), name));

    private static readonly Lazy<Seq<string>> s_settings = new(static () => toSeq(Items.Select(static folder => folder.Setting).Distinct(StringComparer.Ordinal)).Strict());

    private static UserFolder Rendered(string kind) => new(OutputSetting, root => Path.Join(root, kind), name => Path.Join(Cached(name), kind));

    public string Setting { get; }

    // --- [PATHS]

    public string Of(IConfiguration settings, string name) => Resolved(settings, name).Path;

    public (string Path, Option<SettingRejection> Rejection) Resolved(IConfiguration settings, string name) {
        (Option<string> root, Option<SettingRejection> rejection) = Root(settings, Setting);
        return (root.Match(Some: Within, None: () => Fallback(name)), rejection);
    }

    internal static (string Directory, Seq<SettingRejection> Rejected) Read(IConfiguration settings, string name)
        => (Log.Of(settings, name), s_settings.Value.Choose(key => Root(settings, key).Rejection).Strict());

    private static (Option<string> Path, Option<SettingRejection> Rejection) Root(IConfiguration settings, string key)
        => settings[key] switch {
            null => (None, None),
            var path when Path.IsPathFullyQualified(path) => (path, None),
            var path => (None, new SettingRejection(key, path, "a fully qualified folder path")),
        };

    [UseDelegateFromConstructor]
    private partial string Within(string root);

    [UseDelegateFromConstructor]
    private partial string Fallback(string name);

    // --- [DEFAULTS]

    private static string Local => Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData, Environment.SpecialFolderOption.DoNotVerify);

    private static string LinuxState => Based("XDG_STATE_HOME", Home(".local", "state"));

    private static string Cached(string name)
        => OperatingSystem.IsMacOS()
            ? Path.Join(Optional(Environment.GetFolderPath(Environment.SpecialFolder.InternetCache, Environment.SpecialFolderOption.DoNotVerify))
                .Filter(Path.IsPathFullyQualified).IfNone(static () => Home("Library", "Caches")), name)
        : OperatingSystem.IsWindows() ? Path.Join(Local, name, "Cache")
        : Path.Join(Based("XDG_CACHE_HOME", Home(".cache")), name);

    private static string Based(string variable, string fallback) => Optional(Environment.GetEnvironmentVariable(variable)).Filter(Path.IsPathFullyQualified).IfNone(fallback);

    private static string Home(params ReadOnlySpan<string> segments)
        => Path.Join([Environment.GetFolderPath(Environment.SpecialFolder.UserProfile, Environment.SpecialFolderOption.DoNotVerify), .. segments]);
}
