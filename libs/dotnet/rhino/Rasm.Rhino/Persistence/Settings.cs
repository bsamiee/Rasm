using System.Collections.Generic;
using System.Reflection;
using System.Runtime.CompilerServices;
using Microsoft.Extensions.Configuration;
using Rhino;
using Rhino.Commands;
using Rhino.PlugIns;

namespace Rasm.Rhino.Persistence;

// --- [TYPES] ---------------------------------------------------------------------------

internal delegate bool SettingRead<T>(PersistentSettings settings, string key, out T value);

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SettingsRoot {
    internal abstract Fin<PersistentSettings> Settings { get; }

    internal abstract Option<PlugIn> Owner { get; }

    public sealed record PlugInNode(Guid Id) : SettingsRoot {
        internal override Fin<PersistentSettings> Settings => PersistentSettings.FromPlugInId(Id);

        internal override Option<PlugIn> Owner => Optional(PlugIn.Find(Id));
    }

    public sealed record CommandNode(Command Command) : SettingsRoot {
        internal override Fin<PersistentSettings> Settings => Command.Settings;

        internal override Option<PlugIn> Owner => Optional(Command.PlugIn);
    }

    public sealed record WindowPositionNode(Guid Id) : SettingsRoot {
        internal override Fin<PersistentSettings> Settings => Conversions.Required(Owner).Map(static plugIn => plugIn.WindowPositionSettings);

        internal override Option<PlugIn> Owner => Optional(PlugIn.Find(Id));
    }
}

public sealed record SettingsNode(SettingsRoot Root, Seq<string> Path = default) {

    // --- [NODES]

    public static SettingsNode Application => new(new SettingsRoot.PlugInNode(RhinoApp.CurrentRhinoId));

    public static SettingsNode Current => new(new SettingsRoot.PlugInNode(Session.PlugIn.Id));

    public static SettingsNode Options => Application.Child("Options");

    internal bool OwnedByRhino => Root == Application.Root;

    public SettingsNode Child(string key) => this with { Path = Path.Add(key) };

    public IO<Option<PersistentSettings>> Existing =>
        IO.lift(() => Root.Settings.Map(root => Path.Fold(Some(root), static (held, key) =>
            held.Bind(parent => Conversions.Present(parent.TryGetChild(key, out PersistentSettings child), child)))));

    public IO<PersistentSettings> Created =>
        IO.lift(() => Root.Settings.Map(root => Path.Fold(root, static (parent, key) => parent.AddChild(key))));

    public IO<Unit> Delete(string key) =>
        from found in Existing
        from deleted in IO.lift(() => found.Filter(node => node.ChildKeys.Contains(key)).Iter(node => node.DeleteChild(key)))
        select deleted;

    // --- [READS]

    public IO<Option<T>> Default<T>(string key) where T : notnull =>
        from found in Existing
        from value in IO.lift(() => found.Bind(node => SettingOverloads<T>.Default(node, key)))
        select value;

    public IO<Seq<(string Key, Option<Type> Type)>> Keys =>
        from found in Existing
        from keys in IO.lift(() => found.ToSeq()
            .Bind(static node => Names(node).Values.Map(key => (Key: key, Type: Conversions.Present(node.TryGetSettingType(key, out Type type), type))))
            .Strict())
        select keys;

    public IO<Seq<SettingsNode>> Children =>
        from found in Existing
        from children in IO.lift(() => found.ToSeq().Bind(static node => toSeq(node.ChildKeys)).Map(Child).Strict())
        select children;

    internal static (Seq<string> Children, Seq<string> Values) Names(PersistentSettings settings) => (toSeq(settings.ChildKeys), toSeq(settings.Keys));

    // --- [EVENTS]

    public HostEvent<Unit> Saved => Saves.Signal;

    public HostEvent<PersistentSettingsSavedEventArgs> SavedByAnotherRhino =>
        Saves.Choose(static args => Conversions.Present(!args.SavedByThisRhino, args));

    private HostEvent<PersistentSettingsSavedEventArgs> Saves =>
        OwnedByRhino
            ? s_rhinoSaves
            : new($"{Root}.{nameof(PlugIn.SettingsSaved)}", deliver =>
                IO.lift(() => Root.Owner).Bind(found => found.Match(
                    Some: plugIn => Subscriptions.On<PersistentSettingsSavedEventArgs>(h => plugIn.SettingsSaved += h, h => plugIn.SettingsSaved -= h).Attach(deliver),
                    None: static () => IO.pure(unit))));

    private static readonly HostEvent<PersistentSettingsSavedEventArgs> s_rhinoSaves =
        Subscriptions.On<PersistentSettingsSavedEventArgs>(static handler => add_SettingsSaved(owner: null, handler), static handler => remove_SettingsSaved(owner: null, handler));

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void add_SettingsSaved([UnsafeAccessorType("Rhino.RhinoApp, RhinoCommon")] object? owner, EventHandler<PersistentSettingsSavedEventArgs> value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void remove_SettingsSaved([UnsafeAccessorType("Rhino.RhinoApp, RhinoCommon")] object? owner, EventHandler<PersistentSettingsSavedEventArgs> value);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PersistentSettingsConfigurationProvider(Func<PersistentSettings> root) : ConfigurationProvider {
    public override void Load() => Data = new Dictionary<string, string?>(Rows(root(), []), StringComparer.OrdinalIgnoreCase);

    private static Seq<KeyValuePair<string, string?>> Rows(PersistentSettings settings, Seq<string> path) =>
        SettingsNode.Names(settings) switch {
            var (children, values) =>
                values.Choose(key => SettingOverloads<string>.Read(settings, key).Map(value => KeyValuePair.Create(ConfigurationPath.Combine(path.Add(key)), (string?)value)))
                + children.Choose(key => Conversions.Present(settings.TryGetChild(key, out PersistentSettings child), (Key: key, Child: child))).Bind(row => Rows(row.Child, path.Add(row.Key))),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SettingOverloads<T> where T : notnull {

    // --- [OVERLOADS]

    private static readonly Option<SettingRead<T>> s_reader = Bound<SettingRead<T>>(static name =>
        name is not (nameof(PersistentSettings.TryGetDefault) or nameof(PersistentSettings.TryGetSettingIsReadOnly) or nameof(PersistentSettings.TryGetSettingIsHiddenFromUserInterface)));

    private static readonly Option<SettingRead<T>> s_defaultReader = Bound<SettingRead<T>>(static name => name is nameof(PersistentSettings.TryGetDefault));

    private static readonly Option<Action<PersistentSettings, string, T>> s_writer =
        Bound<Action<PersistentSettings, string, T>>(static name => name is not nameof(PersistentSettings.SetDefault));

    private static readonly Option<Action<PersistentSettings, string, T>> s_defaultWriter =
        Bound<Action<PersistentSettings, string, T>>(static name => name is nameof(PersistentSettings.SetDefault))
        || Bound<Func<PersistentSettings, string, T, T>>(static _ => true)
            .Map(static Action<PersistentSettings, string, T> (read) => (settings, key, fallback) => read(settings, key, fallback));

    private static Option<TDelegate> Bound<TDelegate>(Func<string, bool> named) where TDelegate : Delegate =>
        from signature in Optional(typeof(TDelegate).GetMethod(nameof(Action.Invoke)))
        from method in toSeq(typeof(PersistentSettings).GetMethods(BindingFlags.Public | BindingFlags.Instance))
            .Filter(method => method.IsGenericMethodDefinition == typeof(T).IsEnum && named(method.Name))
            .Map(static method => method.IsGenericMethodDefinition ? method.MakeGenericMethod(typeof(T)) : method)
            .Find(method => method.ReturnType == signature.ReturnType && Types(method).Prepend(typeof(PersistentSettings)).SequenceEqual(Types(signature)))
        select method.CreateDelegate<TDelegate>();

    private static IEnumerable<Type> Types(MethodInfo method) => method.GetParameters().Select(static parameter => parameter.ParameterType);

    // --- [VALUES]

    internal static Fin<Unit> Supported => Fault.Unless(s_reader.IsSome && s_writer.IsSome, RhinoReason.Unsupported, typeof(T));

    internal static Option<T> Read(PersistentSettings settings, string key) => s_reader.Bind(read => Present(read, settings, key));

    internal static Option<T> Default(PersistentSettings settings, string key) =>
        typeof(T).IsEnum
            ? Conversions.Present(settings.TryGetDefault(key, out int stored), stored).Map(static held => (T)Enum.ToObject(typeof(T), held))
            : s_defaultReader.Bind(read => Present(read, settings, key));

    internal static Unit Write(PersistentSettings settings, string key, T value) => s_writer.Iter(write => write(settings, key, value));

    internal static Unit Register(PersistentSettings settings, string key, T fallback, Option<Func<T, bool>> rule) {
        s_defaultWriter.Iter(write => write(settings, key, fallback));
        return rule.Iter(check => settings.RegisterSettingsValidator<T>(key, (_, args) => args.Cancel = !check(args.NewValue)));
    }

    private static Option<T> Present(SettingRead<T> read, PersistentSettings settings, string key) =>
        read(settings, key, out T value) && value is not (null or string { Length: 0 }) ? Some(value) : None;
}
