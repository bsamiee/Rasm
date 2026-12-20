using Microsoft.Extensions.Configuration;

namespace Rasm.Telemetry;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class UserFolder {

    // --- [ITEMS]

    private const string OutputSetting = "OUTPUT_DIR";

    public static readonly UserFolder Log = new(OutputSetting, "log", static name =>
        OperatingSystem.IsMacOS() ? Home("Library", "Logs", name)
        : OperatingSystem.IsWindows() ? Path.Join(Local, name, "Logs")
        : Path.Join(LinuxState, name));
    public static readonly UserFolder Image = Rendered("image");
    public static readonly UserFolder Video = Rendered("video");
    public static readonly UserFolder Audio = Rendered("audio");
    public static readonly UserFolder Cache = new("CACHE_DIR", "", Cached);
    public static readonly UserFolder State = new("STATE_DIR", "", static name => Path.Join(OperatingSystem.IsLinux() ? LinuxState : Local, name));
    public static readonly UserFolder Runtime = new("RUNTIME_DIR", "", static name =>
        Path.Join(OperatingSystem.IsLinux() ? Based("XDG_RUNTIME_DIR", UserTemporary) : Path.GetTempPath(), name));

    private static readonly Lazy<Seq<string>> s_settings = new(static () => toSeq(Items.Select(static folder => folder.Setting).Distinct(StringComparer.Ordinal)).Strict());

    public string Setting { get; }

    private readonly string _child;
    private readonly Func<string, string> _fallback;

    // --- [PATHS]

    public string Of(IConfiguration settings, string name) => Resolved(settings, name).Path;

    public (string Path, Option<SettingRejection> Rejection) Resolved(IConfiguration settings, string name) {
        (Option<string> root, Option<SettingRejection> rejection) = Root(settings, Setting);
        return (Resolve(name, root), rejection);
    }

    public static (Func<UserFolder, string> Path, Seq<SettingRejection> Rejected) Read(IConfiguration settings, string name) {
        FrozenDictionary<string, (Option<string> Path, Option<SettingRejection> Rejection)> roots =
            s_settings.Value.ToFrozenDictionary(static key => key, key => Root(settings, key), StringComparer.Ordinal);
        return (folder => folder.Resolve(name, roots[folder.Setting].Path), s_settings.Value.Choose(key => roots[key].Rejection).Strict());
    }

    private string Resolve(string name, Option<string> root) => root.Match(Some: path => Path.Join(path, _child), None: () => _fallback(name));

    private static (Option<string> Path, Option<SettingRejection> Rejection) Root(IConfiguration settings, string key)
        => SettingRejection.Decode(settings, key, "a fully qualified folder path", Absolute);

    // --- [DEFAULTS]

    private static UserFolder Rendered(string kind) => new(OutputSetting, kind, name => Path.Join(Cached(name), kind));

    private static string Local => SpecialFolder(Environment.SpecialFolder.LocalApplicationData).IfNone(UserTemporary);

    private static string LinuxState => Based("XDG_STATE_HOME", static () => Home(".local", "state"));

    private static string Cached(string name)
        => OperatingSystem.IsMacOS()
            ? Path.Join(SpecialFolder(Environment.SpecialFolder.InternetCache).IfNone(static () => Home("Library", "Caches")), name)
        : OperatingSystem.IsWindows() ? Path.Join(Local, name, "Cache")
        : Path.Join(Based("XDG_CACHE_HOME", static () => Home(".cache")), name);

    private static string Based(string variable, Func<string> fallback) => Absolute(Environment.GetEnvironmentVariable(variable)).IfNone(fallback);

    private static string Home(params ReadOnlySpan<string> segments)
        => Path.Join([SpecialFolder(Environment.SpecialFolder.UserProfile).IfNone(UserTemporary), .. segments]);

    private static string UserTemporary() => Path.Join(Path.GetTempPath(), Environment.UserName);

    private static Option<string> SpecialFolder(Environment.SpecialFolder folder) => Absolute(Environment.GetFolderPath(folder, Environment.SpecialFolderOption.DoNotVerify));

    private static Option<string> Absolute(string? path) => Optional(path).Filter(Path.IsPathFullyQualified);
}
