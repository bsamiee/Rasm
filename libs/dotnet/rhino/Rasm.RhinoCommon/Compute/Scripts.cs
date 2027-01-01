using System.Text.Json;
using System.Text.Json.Serialization;

namespace Rasm.RhinoCommon.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record ScriptReply(
    Map<string, JsonElement>? Outputs = null, string? Stdout = null, string? Stderr = null, double? ElapsedMs = null,
    [property: JsonPropertyName("error")] string? Failure = null, string? Type = null, string? Message = null, string? Traceback = null) {
    internal Fin<ScriptResult> Result(ScriptLanguage language)
        => Failure switch {
            null or "" => new ScriptResult(Outputs ?? [], Conversions.Present(Stdout), Conversions.Present(Stderr), Optional(ElapsedMs).Bind(ComputeJson.Elapsed)),
            "ScriptingDisabled" => Fault.Of(RhinoReason.Unsupported, language.Key, inner: Conversions.Present(Message).Map(static text => Error.New(text))),
            "ScriptError" => Fault.Of(RhinoReason.Raised, new ScriptFailure(Conversions.Present(Type), Conversions.Present(Message), Conversions.Present(Traceback),
                Conversions.Present(Stdout), Conversions.Present(Stderr))),
            var other => Fault.Of(RhinoReason.Failed, (language, other, Message)),
        };
}

[SmartEnum<string>]
public sealed partial class ScriptLanguage {
    public static readonly ScriptLanguage Python3 = new("python3");
    public static readonly ScriptLanguage Python2 = new("python2");
    public static readonly ScriptLanguage CSharp = new("csharp");

    public ComputeCall<ScriptResult> Call(string script, Map<string, object> inputs = default, Seq<string> outputs = default)
        => new(
            new Request("script/evaluate", (version, _) => ComputeJson.Written(new {
                Language = Key,
                Script = script,
                Inputs = inputs,
                Outputs = outputs,
                DataVersion = version,
            }, version).Map(json => (json, ComputeJson.Release(inputs.Values)))) {
                Explained = reply => reply.Json.Bind(Decoded) is Fin<ScriptResult>.Fail(var error) && error.Only(RhinoReason.Raised, RhinoReason.Unsupported)
                    ? Some(error) : None,
            },
            (answer, _) => Decoded(answer));

    private Fin<ScriptResult> Decoded(JsonElement answer) => ComputeJson.Read<ScriptReply>(answer).Bind(held => held.Result(this));
}

public sealed record ScriptResult(Map<string, JsonElement> Outputs, Option<string> Stdout, Option<string> Stderr, Option<NodaTime.Duration> Elapsed) {
    public Fin<T> Output<T>(string name) where T : notnull => Outputs.Find(name).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(static value => ComputeJson.Read<T>(value));
}

public sealed record ScriptFailure(Option<string> Type, Option<string> Message, Option<string> Traceback, Option<string> Stdout, Option<string> Stderr);
