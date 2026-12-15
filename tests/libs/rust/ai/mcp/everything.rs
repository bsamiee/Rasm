use core::future::{pending, ready};
use core::num::NonZero;
use core::time::Duration;
use std::error::Report;
use std::sync::{Arc, OnceLock};

use futures::future::OptionFuture;
use futures::{StreamExt as _, stream};
use rasm_mcp::{CompletionRouter, Elicitation, Hub, McpError, Progress, ResourceRouter, Router, Routers, Server, Settings};
use rmcp::handler::server::common::Extension;
use rmcp::handler::server::wrapper::{Json, Parameters};
#[expect(deprecated, reason = "Logging under SEP-2577 is deprecated, and revision 2026-07-28 conformance still checks a server logs only at a requested level")]
use rmcp::model::LoggingMessageNotificationParam;
use rmcp::model::{
    ArgumentInfo, CallToolResult, ClientCapabilities, CompletionContext, ContentBlock, ElicitRequestParams, Implementation, PromptMessage, Resource, ResourceContents, ResourceTemplate, Role,
};
#[expect(deprecated, reason = "Sampling under SEP-2577 is deprecated, and revision 2025-11-25 scenarios still call it")]
use rmcp::model::{CreateMessageRequestParams, SamplingMessage};
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, prompt, prompt_router, tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::{Semaphore, watch};
use tokio::time;
use tokio_stream::wrappers::WatchStream;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(super) const WATCHED: &str = "test://watched-resource";
const IMAGE: &str = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==";
const TEXT: &str = "text/plain";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize, JsonSchema)]
struct Prompted {
    prompt: String,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
struct Asked {
    message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
struct Identity {
    #[schemars(description = "User's response")]
    username: String,
    #[schemars(description = "User's email address")]
    email: String,
}

rmcp::elicit_safe!(Identity);

#[derive(Debug, Clone, Deserialize, JsonSchema)]
struct Arguments {
    arg1: String,
    arg2: String,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
struct Embedded {
    #[serde(rename = "resourceUri")]
    resource_uri: String,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
struct Greeted {
    #[serde(rename = "Name")]
    name: String,
}

#[derive(Debug, Clone, Deserialize)]
struct Row {
    id: String,
}

#[derive(Debug, Clone, Serialize)]
struct Templated {
    id: String,
    #[serde(rename = "templateTest")]
    template_test: bool,
    data: String,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
struct Confirmed {
    ok: bool,
}

rmcp::elicit_safe!(Confirmed);

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
struct Left(Arc<Semaphore>);

impl Drop for Left {
    fn drop(&mut self) { self.0.add_permits(1); }
}

#[derive(Debug, Clone)]
pub(super) struct Everything {
    pub(super) routers: Routers<Self>,
    pub(super) entered: Arc<Semaphore>,
    pub(super) cancelled: Arc<Semaphore>,
    pub(super) kept: Arc<Semaphore>,
    pub(super) watched: watch::Sender<u64>,
}

impl Server for Everything {}

#[tool_router(vis = "pub(super)")]
#[prompt_router]
impl Everything {
    #[tool(description = "Tests simple text response")]
    fn test_simple_text() -> String { "This is a simple text response for testing.".to_owned() }

    #[tool(description = "Tests image content response")]
    fn test_image_content() -> CallToolResult { CallToolResult::success(vec![ContentBlock::image(IMAGE, "image/png")]) }

    #[tool(description = "Tests audio content response")]
    fn test_audio_content() -> CallToolResult { CallToolResult::success(vec![ContentBlock::audio("UklGRiYAAABXQVZFZm10IBAAAAABAAEAQB8AAAB9AAACABAAZGF0YQIAAAA=", "audio/wav")]) }

    #[tool(description = "Tests embedded resource content response")]
    fn test_embedded_resource() -> CallToolResult {
        let resource = ResourceContents::text("This is an embedded resource content.", "test://embedded-resource");
        CallToolResult::success(vec![ContentBlock::resource(resource)])
    }

    #[tool(description = "Tests response with multiple content types (text, image, resource)")]
    fn test_multiple_content_types() -> CallToolResult {
        let resource = ResourceContents::text(r#"{"test":"data","value":123}"#, "test://mixed-content-resource").with_mime_type("application/json");
        CallToolResult::success(vec![ContentBlock::text("Multiple content types test:"), ContentBlock::image(IMAGE, "image/png"), ContentBlock::resource(resource)])
    }

    #[tool(description = "Tests error response handling")]
    fn test_error_handling() -> CallToolResult { CallToolResult::error(vec![ContentBlock::text("This tool intentionally returns an error for testing")]) }

    #[tool(description = "Tests tool that reports progress notifications")]
    async fn test_tool_with_progress(Extension(progress): Extension<Progress>) -> String {
        const TOTAL: f64 = 100.0;
        stream::iter([(0.0, "Starting"), (50.0, "Halfway"), (TOTAL, "Complete")])
            .for_each(async |(done, message)| {
                time::sleep(Duration::from_millis(50)).await;
                progress.report(done, Some(TOTAL), Some(message.to_owned()));
            })
            .await;
        "Progress complete".to_owned()
    }

    #[tool(description = "Tests server-initiated sampling (LLM completion request)")]
    #[expect(deprecated, reason = "Sampling under SEP-2577 is deprecated, and revision 2025-11-25 scenarios still call it")]
    async fn test_sampling(Parameters(Prompted { prompt }): Parameters<Prompted>, context: RequestContext<RoleServer>) -> Result<String, ErrorData> {
        let sampled = context.peer.create_message(CreateMessageRequestParams::new(vec![SamplingMessage::user_text(prompt)], 100)).await;
        let answered = sampled.map_err(|error| ErrorData::internal_error(error.to_string(), None))?;
        let text = answered.message.content.first().and_then(|block| block.as_text()).ok_or_else(|| ErrorData::internal_error("sampling answered no text", None))?;
        Ok(format!("LLM response: {}", text.text))
    }

    #[tool(description = "Tests server-initiated elicitation (user input request)")]
    async fn test_elicitation(Parameters(Asked { message }): Parameters<Asked>, Extension(elicitation): Extension<Elicitation>) -> Result<String, ErrorData> {
        let answered = elicitation.elicit::<Identity>(message).await?;
        let content = serde_json::to_string(&answered).map_err(|error| ErrorData::internal_error(error.to_string(), None))?;
        Ok(format!("User response: action=accept, content={content}"))
    }

    #[tool(description = "Tests elicitation with default values per SEP-1034")]
    async fn test_elicitation_sep1034_defaults(context: RequestContext<RoleServer>) -> Result<String, ErrorData> {
        asked(
            context,
            "Please provide values (all have defaults)",
            json!({
                "type": "object",
                "properties": {
                    "name": { "type": "string", "description": "User's name", "default": "John Doe" },
                    "age": { "type": "integer", "description": "User's age", "default": 30 },
                    "score": { "type": "number", "description": "User's score", "default": 95.5 },
                    "status": { "type": "string", "description": "User's status", "enum": ["active", "inactive", "pending"], "default": "active" },
                    "verified": { "type": "boolean", "description": "Verification status", "default": true }
                }
            }),
        )
        .await
    }

    #[tool(description = "Tests elicitation with enum schema improvements per SEP-1330")]
    async fn test_elicitation_sep1330_enums(context: RequestContext<RoleServer>) -> Result<String, ErrorData> {
        asked(
            context,
            "Test enum schema improvements",
            json!({
                "type": "object",
                "properties": {
                    "untitledSingle": { "type": "string", "enum": ["option1", "option2", "option3"] },
                    "titledSingle": {
                        "type": "string",
                        "oneOf": [
                            { "const": "value1", "title": "First Option" },
                            { "const": "value2", "title": "Second Option" },
                            { "const": "value3", "title": "Third Option" }
                        ]
                    },
                    "legacyEnum": { "type": "string", "enum": ["opt1", "opt2", "opt3"], "enumNames": ["Option One", "Option Two", "Option Three"] },
                    "untitledMulti": { "type": "array", "items": { "type": "string", "enum": ["option1", "option2", "option3"] } },
                    "titledMulti": {
                        "type": "array",
                        "items": {
                            "anyOf": [
                                { "const": "value1", "title": "First Choice" },
                                { "const": "value2", "title": "Second Choice" },
                                { "const": "value3", "title": "Third Choice" }
                            ]
                        }
                    }
                }
            }),
        )
        .await
    }

    #[tool(description = "Fails unless the client declared the sampling capability")]
    #[expect(deprecated, reason = "Sampling under SEP-2577 is deprecated, and revision 2025-11-25 scenarios still call it")]
    fn test_missing_capability(RequestContext { meta, .. }: RequestContext<RoleServer>) -> Result<String, ErrorData> {
        let declared = meta.client_capabilities().unwrap_or_default();
        declared.sampling.map(|_| "sampling is declared".to_owned()).ok_or_else(|| ErrorData::missing_required_client_capability(ClientCapabilities::builder().enable_sampling().build()))
    }

    #[tool(description = "Asks for input inside its own result stream")]
    async fn test_streaming_elicitation(Extension(elicitation): Extension<Elicitation>) -> Result<String, ErrorData> {
        let Identity { username, .. } = elicitation.elicit("Provide a value").await?;
        Ok(username)
    }

    #[tool(description = "Pauses for one confirmation")]
    async fn test_input_required_result_request_state(Extension(elicitation): Extension<Elicitation>) -> Result<String, ErrorData> {
        let Confirmed { ok } = elicitation.elicit("Please confirm").await?;
        Ok(format!("state-ok: {ok}"))
    }

    #[tool(description = "Pauses under a state a client cannot alter")]
    async fn test_input_required_result_tampered_state(Extension(elicitation): Extension<Elicitation>) -> Result<String, ErrorData> {
        let Confirmed { ok } = elicitation.elicit("Please confirm").await?;
        Ok(format!("confirmed: {ok}"))
    }

    #[tool(description = "Pauses for a confirmation in each of two rounds")]
    async fn test_input_required_result_multi_round(Extension(elicitation): Extension<Elicitation>) -> Result<String, ErrorData> {
        let Confirmed { ok: first } = elicitation.elicit("Step 1").await?;
        let Confirmed { ok: second } = elicitation.elicit("Step 2").await?;
        Ok(format!("confirmed: {first}, {second}"))
    }

    #[tool(description = "Logs one message when the request set a log level")]
    #[expect(deprecated, reason = "Logging under SEP-2577 is deprecated, and revision 2026-07-28 conformance still checks a server logs only at a requested level")]
    async fn test_logging_tool(context: RequestContext<RoleServer>) -> Result<String, ErrorData> {
        let logged = OptionFuture::from(context.meta.log_level().map(|level| context.peer.notify_logging_message(LoggingMessageNotificationParam::new(level, Value::from("logLevel was requested")))));
        logged.await.transpose().map_err(|error| ErrorData::internal_error(Report::new(error).to_string(), None))?;
        Ok("logged".to_owned())
    }

    #[tool(description = "Changes the tool list")]
    fn test_trigger_tool_change(&self) -> String {
        const TOGGLED: &str = "greet";
        self.routers.disable(TOGGLED);
        self.routers.enable(TOGGLED);
        "tools changed".to_owned()
    }

    #[tool(description = "Changes the prompt list")]
    fn test_trigger_prompt_change(&self) -> String {
        let mut toggled = Self::prompt_router();
        toggled.remove_route("test_simple_prompt");
        self.routers.prompts(toggled);
        self.routers.prompts(Self::prompt_router());
        "prompts changed".to_owned()
    }

    #[tool(description = "say hi")]
    fn greet(Parameters(Greeted { name }): Parameters<Greeted>) -> String { format!("hi {name}") }

    #[tool(description = "Holds its call open until the client cancels it", annotations(read_only_hint = true))]
    async fn test_held(&self) -> Result<String, ErrorData> {
        self.entered.add_permits(1);
        let _left = Left(Arc::clone(&self.cancelled));
        pending().await
    }

    #[tool(description = "Keeps running after the client cancels it, until the suite releases it")]
    async fn test_kept(&self, context: RequestContext<RoleServer>) -> Result<String, ErrorData> {
        self.entered.add_permits(1);
        context.ct.cancelled().await;
        self.cancelled.add_permits(1);
        let _left = Left(Arc::clone(&self.cancelled));
        let _released = self.kept.acquire().await.map_err(|error| ErrorData::internal_error(error.to_string(), None))?;
        Ok("kept".to_owned())
    }

    #[prompt(name = "test_simple_prompt", description = "A simple prompt without arguments")]
    async fn test_simple_prompt(&self) -> Vec<PromptMessage> { vec![PromptMessage::new_text(Role::User, "This is a simple prompt for testing.")] }

    #[prompt(name = "test_prompt_with_arguments", description = "A prompt with required arguments")]
    async fn test_prompt_with_arguments(&self, Parameters(Arguments { arg1, arg2 }): Parameters<Arguments>) -> Vec<PromptMessage> {
        vec![PromptMessage::new_text(Role::User, format!("Prompt with arguments: arg1='{arg1}', arg2='{arg2}'"))]
    }

    #[prompt(name = "test_prompt_with_embedded_resource", description = "A prompt that includes an embedded resource")]
    async fn test_prompt_with_embedded_resource(&self, Parameters(Embedded { resource_uri }): Parameters<Embedded>) -> Vec<PromptMessage> {
        let embedded = PromptMessage::new_resource(Role::User, resource_uri, Some(TEXT.to_owned()), Some("Embedded resource content for testing.".to_owned()), None, None, None);
        vec![embedded, PromptMessage::new_text(Role::User, "Please process the embedded resource above.")]
    }

    #[prompt(name = "test_prompt_with_image", description = "A prompt that includes image content")]
    async fn test_prompt_with_image(&self) -> Vec<PromptMessage> {
        vec![PromptMessage::new(Role::User, ContentBlock::image(IMAGE, "image/png")), PromptMessage::new_text(Role::User, "Please analyze the image above.")]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn asked(context: RequestContext<RoleServer>, message: &str, schema: Value) -> Result<String, ErrorData> {
    let requested_schema = serde_path_to_error::deserialize(schema).map_err(rasm_mcp::fail)?;
    let params = ElicitRequestParams::FormElicitationParams { meta: None, message: message.to_owned(), requested_schema };
    let answered = context.peer.create_elicitation(params).await.map_err(|error| ErrorData::internal_error(error.to_string(), None))?;
    Ok(format!("Elicitation completed: action={:?}, content={:?}", answered.action, answered.content))
}

pub(super) async fn everything() -> Result<(Arc<Hub<Router<Everything>>>, Everything), McpError> {
    let settings = Settings {
        instructions: Some("Everything server for the MCP suites".to_owned()),
        page: const { NonZero::new(50).unwrap() },
        retention: Duration::from_mins(1),
        task_after: Some(Duration::ZERO),
        ..
    };
    let listed = |uri: &str, name: &str, mime: &str| Resource::new(uri, name).with_mime_type(mime);
    let binary = || ready(vec![ResourceContents::BlobResourceContents { uri: "test://static-binary".to_owned(), mime_type: Some("image/png".to_owned()), blob: IMAGE.to_owned(), meta: None }]);
    let matching = |values: [&str; 3], argument: &ArgumentInfo| ready(Ok::<_, ErrorData>(Vec::from_iter(values.into_iter().filter(|value| value.starts_with(&argument.value)).map(str::to_owned))));
    let resources = ResourceRouter::default()
        .resource(listed("test://static-text", "Static Text Resource", TEXT), |_| ready("This is the content of the static text resource.".to_owned()), |_| stream::pending())
        .resource(listed("test://static-binary", "Static Binary Resource", "image/png"), move |_| binary(), |_| stream::pending())
        .resource(listed(WATCHED, "Watched Resource", TEXT), |_| ready("Watched resource content".to_owned()), |app: Everything| WatchStream::from_changes(app.watched.subscribe()).map(drop))
        .template(
            ResourceTemplate::new("test://template/{id}/data", "Dynamic Resource").with_mime_type("application/json"),
            |_, Row { id }: Row| {
                let data = format!("Data for ID: {id}");
                ready(Json(Templated { id, template_test: true, data }))
            },
            |_, _: Row| stream::pending(),
            move |_: Everything, argument: ArgumentInfo, _: Option<CompletionContext>| matching(["1", "2", "3"], &argument),
        );
    let completions = CompletionRouter::default()
        .prompt("test_prompt_with_arguments".to_owned(), move |_: Everything, argument: ArgumentInfo, _: Option<CompletionContext>| matching(["testing", "tested", "other"], &argument));
    let built = OnceLock::new();
    let registered = async |routers: Routers<Everything>| {
        routers.tools(Everything::tool_router())?;
        routers.prompts(Everything::prompt_router());
        routers.resources(resources)?;
        routers.completions(completions)?;
        let app = Everything { routers, entered: Arc::new(Semaphore::new(0)), cancelled: Arc::new(Semaphore::new(0)), kept: Arc::new(Semaphore::new(0)), watched: watch::Sender::new(0) };
        _ = built.get_or_init(|| app.clone());
        Ok(app)
    };
    let hub = Hub::new(async |notifier| Router::new(Implementation::new("everything", "1.0.0"), settings, notifier, registered).await).await?;
    built.into_inner().map(|app| (hub, app)).ok_or(McpError::Stopping)
}
