using System.Collections.Generic;
using System.Text.Json;

namespace Rasm.RhinoCommon.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record ScriptReply(
    Dictionary<string, JsonElement>? Outputs = null, string? Stdout = null, string? Stderr = null, double? ElapsedMs = null,
    string? Error = null, string? Type = null, string? Message = null, string? Traceback = null);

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
                Inputs = inputs.Pairs.ToDictionary(StringComparer.Ordinal),
                Outputs = outputs.ToArray(),
                DataVersion = version,
            }, version).Map(json => (json, ComputeJson.Release(inputs.Values)))) {
                Explained = reply => reply.Json.Bind(static json => ComputeJson.Read<ScriptReply>(json)).ToOption().Bind(said => said.Error switch {
                    "ScriptError" => Some<Error>(Fault.Of(RhinoReason.Raised, new ScriptFailure(
                        Conversions.Present(said.Type), Conversions.Present(said.Message), Conversions.Present(said.Traceback), Conversions.Present(said.Stdout), Conversions.Present(said.Stderr)))),
                    "ScriptingDisabled" => Some<Error>(Fault.Of(RhinoReason.Unsupported, Key, inner: Conversions.Present(said.Message).Map(static text => Error.New(text)))),
                    _ => None,
                }),
            },
            static (answer, _) => ComputeJson.Read<ScriptReply>(answer).Map(static held => new ScriptResult(
                toMap((held.Outputs ?? [with(StringComparer.Ordinal)]).Select(static output => (output.Key, output.Value))),
                Conversions.Present(held.Stdout),
                Conversions.Present(held.Stderr),
                Optional(held.ElapsedMs).Map(static span => NodaTime.Duration.FromMilliseconds(span)))));
}

public sealed record ScriptResult(Map<string, JsonElement> Outputs, Option<string> Stdout, Option<string> Stderr, Option<NodaTime.Duration> Elapsed) {
    public Fin<T> Output<T>(string name) where T : notnull => Outputs.Find(name).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(static value => ComputeJson.Read<T>(value));
}

public sealed record ScriptFailure(Option<string> Type, Option<string> Message, Option<string> Traceback, Option<string> Stdout, Option<string> Stderr);
