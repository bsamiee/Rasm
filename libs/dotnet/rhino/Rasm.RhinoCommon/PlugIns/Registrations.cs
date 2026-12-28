using System.Reflection;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Compute;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Render.CustomRenderMeshes;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Registration {
    internal sealed record Scan(Type Type, IO<Unit> Prepared, Scanner Scanner) : Registration;

    internal sealed record Direct(Func<PlugIn, IO<Unit>> Register) : Registration;

    public static Registration Of(Func<PlugIn, IO<Unit>> register) => new Direct(register);
}

[SmartEnum]
internal sealed partial class Scanner {
    public static readonly Scanner Contents = new(static (owner, assembly) => Registered(assembly, owner, RenderContent.RegisterContent));
    public static readonly Scanner Effects = new(static (owner, assembly) => Registered(assembly, owner, PostEffect.RegisterPostEffect));
    public static readonly Scanner Providers = new(static (owner, assembly) => IO.lift(() => LightManagerSupport.RegisterProviders(assembly, owner)));
    public static readonly Scanner Modes = new(static (owner, assembly) =>
        (from accepted in Scopes.Acquired(
             IO.lift(() => Conversions.Rows(RealtimeDisplayMode.RegisterDisplayModes(assembly, owner)).Map(static mode => mode.GetType()).Strict()),
             registered => unless(registered.IsEmpty,
                 IO.lift(() => RealtimeDisplayMode.UnregisterDisplayModes(new ScannedAssembly([.. registered]), owner))).As())
         let missing = toSeq(assembly.GetExportedTypes().Except(accepted)).Strict()
         from complete in IO.lift(Fault.Unless(missing.IsEmpty, RhinoReason.Declined, missing))
         select unit).Scoped());

    [UseDelegateFromConstructor]
    public partial IO<Unit> Register(Guid owner, Assembly assembly);

    private static IO<Unit> Registered(Assembly assembly, Guid id, Func<Assembly, Guid, Type[]?> register)
        => IO.lift(() => toSeq(assembly.GetExportedTypes().Except(register(assembly, id) ?? [])).Strict() switch {
            { IsEmpty: true } => Fin.Succ(unit),
            var missing => Fault.Of(RhinoReason.Declined, missing),
        });
}

file sealed class ScannedAssembly(Type[] types) : Assembly {
    public override Type[] GetExportedTypes() => types;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Registrations {
    private static readonly Ref<HashSet<Guid>> s_userData = Ref(HashSet<Guid>());

    // --- [SCANNED]

    public static Registration Content<T>(Option<IO<Unit>> prepared = default) where T : RenderContent => new Registration.Scan(typeof(T), prepared.IfNone(unitIO), Scanner.Contents);

    public static Registration Effect<T>(Option<IO<Unit>> prepared = default) where T : PostEffect => new Registration.Scan(typeof(T), prepared.IfNone(unitIO), Scanner.Effects);

    public static Registration LightManager<T>() where T : LightManagerSupport, new() => new Registration.Scan(typeof(T), unitIO, Scanner.Providers);

    public static Registration DisplayMode<T>() where T : RealtimeDisplayModeClassInfo, new() => new Registration.Scan(typeof(T), unitIO, Scanner.Modes);

    // --- [DIRECT]

    public static Registration MeshProvider<T>() where T : RenderMeshProvider, new()
        => new Registration.Direct(static plugIn =>
            (from provider in use(static () => new T())
             from registered in Calls.Accepted(() => RenderMeshProvider.RegisterProvider(provider, plugIn))
             select unit).Scoped());

    public static Registration Analysis<T>() where T : VisualAnalysisMode, new() => new Registration.Direct(static _ => Calls.Of(static () => VisualAnalysisMode.Register(typeof(T))).Map(unit));

    public static Registration CustomUserData<T>() where T : UserData
        => new Registration.Direct(static plugIn =>
            typeof(T).Assembly == plugIn.Assembly && typeof(T).IsVisible && !typeof(T).IsAbstract
                ? unitIO
                : (from name in IO.lift(Conversions.Required(typeof(T).FullName, subject: typeof(T)))
                   let id = ClassIdAttribute.GetGuid(typeof(T))
                   from prior in s_userData.Exchange(registered => registered.TryAdd(id))
                   from registered in unless(prior.Contains(id),
                       IO.lift(() => {
                           RegisterNative(owner: null, name, typeof(T).GUID, id);
                           UserData.RegisterType(typeof(T));
                       }) | @catch(error => s_userData.Exchange(held => held.Remove(id)).Bind(_ => IO.fail<Unit>(error)))).As()
                   select unit).Uninterrupted.OnMainThread);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "ON_UserData_RegisterCustomUserData")]
    private static extern void RegisterNative([UnsafeAccessorType("UnsafeNativeMethods, RhinoCommon")] object? owner, string name, Guid type, Guid classId);

    public static Registration CustomObject<T>() where T : RhinoObject, new() => new Registration.Direct(static _ => use(static () => new T()).Map(unit).Bracket());

    public static Registration ObjectManager<T>() where T : IDefined<ObjectManagerDefinition> => new Registration.Direct(static _ => T.Definition.Registered);

    public static Registration Endpoint(string prefix, Type operations)
        => new Registration.Direct(_ => ComputeEndpoints.Registered.Bind(rows => rows.Find(row => string.Equals(row.Prefix, prefix.Trim('/'), StringComparison.Ordinal)).Match(
            Some: held => IO.lift(Fault.Unless(held.Operations == operations, RhinoReason.Taken, (prefix, operations))),
            None: () => ComputeEndpoints.Register(prefix, operations))));

    // --- [REGISTRATION]

    public static IO<Unit> Register(PlugIn plugIn, params Seq<Registration> rows)
        => toSeq(rows.OfType<Registration.Scan>().GroupBy(static row => row.Scanner))
            .IterM(group => toSeq(group).IterM(static row => row.Prepared)
                >> group.Key.Register(plugIn.Id, new ScannedAssembly([.. group.Select(static row => row.Type).Distinct()])))
            >> toSeq(rows.OfType<Registration.Direct>()).IterM(row => row.Register(plugIn));
}
