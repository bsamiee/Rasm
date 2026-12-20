using Rhino.FileIO;
using System.Text.Json;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [MODELS] ----------------------------------------------------------------------------

public sealed record ScriptEvaluationRequest {
    private ScriptEvaluationRequest(ScriptLanguage language, string script, Map<string, JsonElement> inputs, Seq<string> outputs, Option<int> dataVersion)
        => (Language, Script, Inputs, Outputs, DataVersion) = (language, script, inputs, outputs, dataVersion);

    public ScriptLanguage Language { get; }

    public string Script { get; }

    public Map<string, JsonElement> Inputs { get; }

    public Seq<string> Outputs { get; }

    public Option<int> DataVersion { get; }

    public static Fin<ScriptEvaluationRequest> From(
        ScriptLanguage language, string script, Map<string, JsonElement> inputs = default, Seq<string> outputs = default, Option<int> dataVersion = default)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(script), RhinoReason.Invalid, language),
                dataVersion.Traverse(static version => Fault.Unless(version >= SerializationOptions.MinRhinoVersion, RhinoReason.OutOfRange, version)).As())
            .Apply((_, _) => new ScriptEvaluationRequest(language, script, inputs, outputs.Strict(), dataVersion))
            .As();
}

public sealed record ScriptEvaluationResult(ScriptLanguage Language, Map<string, JsonElement> Outputs, Option<string> Stdout, Option<string> Stderr, Option<NodaTime.Duration> Elapsed) {
    public Fin<T> Output<T>(string name) where T : notnull => Outputs.Find(name).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(ComputeJson.Deserialize<T>);
}

public sealed record ScriptFailure(Option<string> Type, Option<string> Message, Option<string> Traceback, Option<string> Stdout, Option<string> Stderr);
