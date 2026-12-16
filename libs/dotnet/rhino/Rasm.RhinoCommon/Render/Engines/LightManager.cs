using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Engines;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EngineLight(LightState Light, Option<uint> ObjectSerial);

public sealed record LightSolo(Func<RhinoDoc, Guid, bool, IO<Unit>> Set, Func<RhinoDoc, IO<int>> Count);

public sealed record LightManagerDefinition(Func<RhinoDoc, IO<Seq<EngineLight>>> Read, Func<RhinoDoc, Guid, LightSpec, IO<Unit>> Modify) {
    public Option<Func<RhinoDoc, Guid, IO<Option<EngineLight>>>> Find { get; init; }
    public Option<Func<RhinoDoc, Guid, IO<Unit>>> Delete { get; init; }
    public Option<Func<RhinoDoc, Guid, IO<Unit>>> Restore { get; init; }
    public Option<Func<RhinoDoc, Seq<Guid>, IO<Unit>>> Group { get; init; }
    public Option<Func<RhinoDoc, Seq<Guid>, IO<Unit>>> Ungroup { get; init; }
    public Option<Func<RhinoDoc, Seq<Guid>, IO<Unit>>> Edit { get; init; }
    public Option<LightSolo> Solo { get; init; }
}

// --- [SERVICES] ------------------------------------------------------------------------

file static class LightProviders {
    [UnsafeAccessor(UnsafeAccessorKind.StaticField, Name = "g_all_providers")]
    internal static extern ref Dictionary<int, LightManagerSupport> All(LightManagerSupport? owner);
}

public abstract class DefinedLightManager<TSelf> : LightManagerSupport where TSelf : DefinedLightManager<TSelf>, IDefined<LightManagerDefinition> {

    // --- [IDENTITY]

    public sealed override Guid PluginId() => Session.PlugIn.Map(static plugIn => plugIn.Id).IfFail(Guid.Empty);

    public sealed override Guid RenderEngineId() => PluginId();

    // --- [READS]

    public sealed override void GetLights(RhinoDoc doc, ref LightArray light_array) {
        LightArray lights = light_array;
        ignore(Session.Run(
            from gamma in Lights.PreProcessGamma(doc)
            from held in TSelf.Definition.Read(doc)
            from appended in Products.Each(held.Map(engine =>
                (from staged in use(static () => new Light())
                 from written in Staged(staged, engine.Light, gamma)
                 from added in IO.lift(() => lights.Append(written))
                 select added).Bracket()))
            select unit));
    }

    public sealed override bool LightFromId(RhinoDoc doc, Guid uuid, ref Light light) {
        Light target = light;
        return Session.Run(
                Held(doc, uuid)
                    .Bind(held => held.Traverse(engine => Lights.PreProcessGamma(doc).Bind(gamma => Staged(target, engine.Light, gamma))).As())
                    .Map(static staged => staged.IsSome))
            .IfFail(alternative: false);
    }

    public sealed override int ObjectSerialNumberFromLight(RhinoDoc doc, ref Light light) {
        Guid id = light.Id;
        return Session.Run(Held(doc, id).Map(static held => unchecked((int)Conversions.Unset(held.Bind(static engine => engine.ObjectSerial))))).IfFail(0);
    }

    public sealed override string LightDescription(RhinoDoc doc, ref Light light) {
        Guid id = light.Id;
        return Session.Run(Held(doc, id).Map(static held => Conversions.Unset(held.Map(static engine => engine.Light.Description)))).IfFail("");
    }

    private static IO<Option<EngineLight>> Held(RhinoDoc doc, Guid id)
        => TSelf.Definition.Find.Map(find => find(doc, id)).IfNone(() => TSelf.Definition.Read(doc).Map(held => held.Find(engine => engine.Light.Id == id)));

    private static IO<Light> Staged(Light target, LightState state, float gamma)
        => state.Spec.Written(gamma).Run(target).Bind(written => IO.lift(() => written.Id = state.Id).Map(_ => written));

    // --- [EDITS]

    public sealed override void ModifyLight(RhinoDoc doc, Light light)
        => ignore(Session.Run(
            from spec in IO.lift(() => LightSpec.Of(light).Bind(found => found.ToFin(Fault.Of(RhinoReason.Mismatched, light.LightStyle))))
            from modified in TSelf.Definition.Modify(doc, light.Id, spec)
            from notified in Changed(doc, LightMangerSupportCustomEvent.light_modified)
            select unit));

    public sealed override bool DeleteLight(RhinoDoc doc, Light light, bool bUndelete)
        => Session.Run(
                (bUndelete
                    ? TSelf.Definition.Restore.Traverse(restore => restore(doc, light.Id).Bind(_ => Changed(doc, LightMangerSupportCustomEvent.light_undeleted)))
                    : TSelf.Definition.Delete.Traverse(delete => delete(doc, light.Id).Bind(_ => Changed(doc, LightMangerSupportCustomEvent.light_deleted)))).As()
                .Map(static edited => edited.IsSome))
            .IfFail(alternative: false);

    public sealed override bool OnEditLight(RhinoDoc doc, ref LightArray light_array)
        => Session.Run(Requested(light_array, TSelf.Definition.Edit.Map(edit => par(edit, doc)))).IfFail(alternative: false);

    public sealed override void GroupLights(RhinoDoc doc, ref LightArray light_array)
        => ignore(Session.Run(Requested(light_array, TSelf.Definition.Group.Map(group => par(group, doc)))));

    public sealed override void UnGroup(RhinoDoc doc, ref LightArray light_array)
        => ignore(Session.Run(Requested(light_array, TSelf.Definition.Ungroup.Map(ungroup => par(ungroup, doc)))));

    private static IO<bool> Requested(LightArray lights, Option<Func<Seq<Guid>, IO<Unit>>> request)
        => request.Traverse(apply => IO.lift(() => toSeq(Range(0, lights.Count())).Map(index => lights.ElementAt(index).Id).Strict()).Bind(apply)).As()
            .Map(static applied => applied.IsSome);

    // --- [SOLO]

    public sealed override bool SetLightSolo(RhinoDoc doc, Guid uuid_light, bool bSolo)
        => Session.Run(TSelf.Definition.Solo
                .Map(solo => solo.Set(doc, uuid_light, bSolo).Map(static _ => true))
                .IfNone(() => IO.lift(() => base.SetLightSolo(doc, uuid_light, bSolo))))
            .IfFail(alternative: false);

    public sealed override bool GetLightSolo(RhinoDoc doc, Guid uuid_light)
        => Session.Run(TSelf.Definition.Solo
                .Map(_ => Held(doc, uuid_light).Map(static held => held.Exists(static engine => engine.Light.Solo)))
                .IfNone(() => IO.lift(() => base.GetLightSolo(doc, uuid_light))))
            .IfFail(alternative: false);

    public sealed override int LightsInSoloStorage(RhinoDoc doc)
        => Session.Run(TSelf.Definition.Solo.Map(solo => solo.Count(doc)).IfNone(() => IO.lift(() => base.LightsInSoloStorage(doc)))).IfFail(0);

    // --- [NOTICES]

    public IO<Unit> Changed(RhinoDoc doc, LightMangerSupportCustomEvent change)
        => IO.lift(() => {
            Light? none = null;
            OnCustomLightEvent(doc, change, ref none);
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DefinedLightManager {
    public static IO<TSelf> Registered<TSelf>() where TSelf : DefinedLightManager<TSelf>, IDefined<LightManagerDefinition>
        => IO.lift(static () => Conversions.Required(
            LightProviders.All(owner: null).OrderByDescending(static row => row.Key).Select(static row => row.Value).OfType<TSelf>().FirstOrDefault(),
            subject: typeof(TSelf))).OnMainThread;
}
