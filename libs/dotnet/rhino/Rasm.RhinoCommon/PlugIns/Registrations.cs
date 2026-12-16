using System.Reflection;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Engines;
using Rasm.RhinoCommon.UI.Views;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Render.CustomRenderMeshes;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class HostScan {
    public static readonly HostScan Content = new(static (plugIn, scanned) => IO.lift(() => ignore(RenderContent.RegisterContent(scanned, plugIn.Id))));
    public static readonly HostScan Effect = new(static (plugIn, scanned) => IO.lift(() => ignore(PostEffect.RegisterPostEffect(scanned, plugIn.Id))));
    public static readonly HostScan MeshProvider = new(static (plugIn, scanned) => IO.lift(() => RenderMeshProvider.RegisterProviders(scanned, plugIn)));
    public static readonly HostScan LightManager = new(static (plugIn, scanned) => IO.lift(() => LightManagerSupport.RegisterProviders(scanned, plugIn.Id)));

    [UseDelegateFromConstructor]
    internal partial IO<Unit> Registered(PlugIn plugIn, Assembly scanned);
}

public closed record Registration {
    public sealed record Scanned(Type Type, HostScan Scan) : Registration;

    public sealed record Typed(Type Type, IO<Unit> Registered) : Registration;
}

internal sealed class ScannedAssembly(Assembly assembly, Seq<Type> types) : Assembly {
    private readonly Type[] _types = [.. types];

    public override string? FullName => assembly.FullName;

    public override Type[] GetExportedTypes() => _types;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Registrations {

    // --- [ROWS]

    public static Registration Content<T>() where T : RenderContent => new Registration.Scanned(typeof(T), HostScan.Content);

    public static Registration Effect<T>() where T : PostEffect => new Registration.Scanned(typeof(T), HostScan.Effect);

    public static Registration MeshProvider<T>() where T : RenderMeshProvider => new Registration.Scanned(typeof(T), HostScan.MeshProvider);

    public static Registration LightManager<T>() where T : LightManagerSupport => new Registration.Scanned(typeof(T), HostScan.LightManager);

    public static Registration Engine<T>() where T : RealtimeEngine<T>, IDefined<RealtimeDefinition>, new() => new Registration.Typed(typeof(T), RealtimeEngine.Register<T>());

    public static Registration Analysis<T>() where T : VisualAnalysisMode
        => new Registration.Typed(typeof(T), Products.Of(static () => VisualAnalysisMode.Register(typeof(T))).Map(static _ => unit));

    public static Registration UserData<T>() where T : UserData
        => new Registration.Typed(
            typeof(T),
            IO.lift(static () => RegisterNative(owner: null, Conversions.Unset(Optional(typeof(T).FullName)), typeof(T).GUID, Optional(typeof(T).GetCustomAttribute<ClassIdAttribute>()).Map(static declared => declared.Id).IfNone(typeof(T).GUID)))
            >> IO.lift(static () => RegisterType(owner: null, typeof(T))));

    public static Registration CustomObject<T>() where T : RhinoObject, new()
        => new Registration.Typed(typeof(T), use(IO.lift(static () => new T())).Map(static _ => unit).Bracket());

    public static Registration ObjectManager<T>() where T : IDefined<ObjectManagerDefinition> => new Registration.Typed(typeof(T), T.Definition.Registered);

    // --- [REGISTRATION]

    internal static IO<Unit> Register(PlugIn plugIn, Assembly body, Seq<Registration> rows)
        => Products.Each(
                toSeq(rows
                        .Choose(static row => row switch {
                            Registration.Scanned scanned => Some(scanned),
                            Registration.Typed => Option<Registration.Scanned>.None,
                        })
                        .GroupBy(static row => row.Scan))
                    .Map(group => group.Key.Registered(plugIn, new ScannedAssembly(body, toSeq(group).Map(static row => row.Type))))
                + rows.Choose(static row => row switch {
                    Registration.Typed { Registered: var registered } => Some(registered),
                    Registration.Scanned => Option<IO<Unit>>.None,
                }))
            .Map(static _ => unit);

    // --- [HOST_MEMBERS]

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "RegisterType")]
    private static extern void RegisterType(UserData? owner, Type type);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "ON_UserData_RegisterCustomUserData")]
    private static extern void RegisterNative([UnsafeAccessorType("UnsafeNativeMethods, RhinoCommon")] object? owner, string name, Guid type, Guid classId);
}
