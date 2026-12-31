use core::panic::Location;
use std::io;

use http::uri::InvalidUri;
use rasm_mcp::McpError;
use rasm_mcp::errors::{Attachment, Remedy as _, StdioError, ToolError, fail, refuse};
use rasm_mcp::handles::HandleError;
use rasm_mcp::http::ServeError;
use rasm_mcp::routing::RouterError;
use rmcp::model::{ElicitationAction, ErrorCode};
use rmcp::service::{QuitReason, ServerInitializeError};
use rmcp::transport::async_rw::JsonRpcMessageCodecError;
use rmcp::{ErrorData, ServiceError};
use rstest::rstest;
use serde_json::{Value, json};
use sysexits::ExitCode;
use tokio::task::JoinError;
use tokio::time::error::Elapsed;
use uuid::Uuid;

use crate::protocol::completed_text;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Io(io::Error),
    Http(reqwest::Error),
    Json(serde_json::Error),
    Framing(JsonRpcMessageCodecError),
    Protocol(serde_path_to_error::Error<serde_json::Error>),
    Mcp(McpError),
    Handle(HandleError<Uuid>),
    Router(RouterError),
    ErrorData(ErrorData),
    Elapsed(Elapsed),
    Authority(InvalidUri),
    Serve(ServeError),
    Receive(tokio::sync::oneshot::error::RecvError),
    Signal(tokio::sync::mpsc::error::SendError<()>),
    Initialize(Box<ServerInitializeError>),
    Join(JoinError),

    #[display("server quit: {_0:?}")]
    Peer(#[error(not(source))] QuitReason),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::resource_not_found(McpError::ResourceNotFound { uri: "app://x".into() }, ErrorCode::RESOURCE_NOT_FOUND, json!({"_tag":"ResourceNotFound","uri":"app://x","next":{"method":"resources/list"}}))]
#[case::stopping(McpError::Stopping, ErrorCode::INTERNAL_ERROR, json!({"_tag":"Stopping","next":"retry"}))]
#[case::task(McpError::Task { task: "t1".to_owned() }, ErrorCode::INVALID_PARAMS, json!({"_tag":"Task","task":"t1"}))]
fn mcp_error_maps_code_remedy_and_serialized_error_data(#[case] error: McpError, #[case] code: ErrorCode, #[case] expected: Value) {
    let data = ErrorData::from(error);
    assert_eq!((data.code, data.data), (code, Some(expected)), "ErrorData includes the typed refusal and remedy");
}

#[rstest]
#[case::request_state(RouterError::RequestState, ErrorCode::INVALID_PARAMS, Some("retry without requestState"))]
#[case::tool_not_found(RouterError::ToolNotFound { tool: "x".into(), nearest: vec!["y".into()] }, ErrorCode::INVALID_PARAMS, None)]
#[case::elicitation_declined(RouterError::Elicitation { action: ElicitationAction::Decline }, ErrorCode::INTERNAL_ERROR, None)]
#[case::elicitation_cancelled(RouterError::Elicitation { action: ElicitationAction::Cancel }, ErrorCode::INTERNAL_ERROR, Some("retry"))]
#[case::unsupported(RouterError::Unsupported, ErrorCode::INTERNAL_ERROR, None)]
#[case::abandoned(RouterError::Abandoned, ErrorCode::INTERNAL_ERROR, Some("retry"))]
fn router_error_maps_remedy_and_tool_error_result(#[case] error: RouterError, #[case] code: ErrorCode, #[case] expected_next: Option<&str>) -> Result<(), Failure> {
    assert_eq!(error.code(), code, "router error code");
    assert_eq!(error.next().map(|next| next.to_string()), expected_next.map(str::to_owned), "router next remedy");
    let (is_error, text) = completed_text(ToolError(error))?;
    assert_eq!(is_error, Some(true), "ToolError sets is_error = true");
    assert_eq!(text.rsplit_once("\nnext:").map(|(_, next)| next.trim_start()), expected_next, "tool error guidance: {text}");
    Ok(())
}

#[test]
fn fail_refuse_and_stdio_exit_codes_follow_contract() {
    let original = ErrorData::invalid_params("bad arg", None);
    assert_eq!(refuse(ServiceError::McpError(original.clone())), original, "refuse preserves McpError");
    assert_eq!(refuse(ServiceError::UnexpectedResponse).code, ErrorCode::INTERNAL_ERROR, "refuse converts non-McpError via fail");
    assert_eq!(fail(io::Error::other("boom")).code, ErrorCode::INTERNAL_ERROR, "fail produces INTERNAL_ERROR");

    let attachment_err = StdioError::Attachment { attachment: Attachment::Terminal, source: io::Error::from(io::ErrorKind::PermissionDenied) };
    assert_eq!(ExitCode::from(attachment_err), ExitCode::NoPerm, "Attachment delegates to io::Error ExitCode");
    let router_err = StdioError::Router(RouterError::RequestState);
    assert_eq!(ExitCode::from(router_err), ExitCode::Software, "Router StdioError maps to Software");
}
