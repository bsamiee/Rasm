use std::io;

use rasm_mcp::{Attachment, McpError, Next, Remedy as _, RouterError, StdioError, ToolError, fail, refuse};
use rmcp::handler::server::tool::IntoCallToolResult as _;
use rmcp::model::{CallToolResponse, ConstString as _, ElicitationAction, ErrorCode, ListResourcesRequestMethod};
use rmcp::{ErrorData, ServiceError};
use rstest::rstest;
use sysexits::ExitCode;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::resource_not_found(McpError::ResourceNotFound { uri: "app://x".to_owned() }, ErrorCode::RESOURCE_NOT_FOUND, Some("resources/list"))]
#[case::stopping(McpError::Stopping, ErrorCode::INTERNAL_ERROR, Some("retry"))]
#[case::task(McpError::Task { task: "t1".to_owned() }, ErrorCode::INVALID_PARAMS, None)]
fn mcp_error_maps_code_remedy_and_serialized_error_data(#[case] error: McpError, #[case] code: ErrorCode, #[case] expected_next: Option<&str>) {
    assert_eq!(error.code(), code, "error code matches contract");
    assert_eq!(error.next().map(|next| next.to_string()), expected_next.map(str::to_owned), "next remedy text matches");
    let data = ErrorData::from(error);
    assert_eq!(data.code, code, "ErrorData preserves code");
    assert!(data.data.is_some(), "ErrorData attaches structured JSON data");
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
    let CallToolResponse::Complete(result) = ToolError(error).into_call_tool_result()? else {
        return Err(Failure::Missing("complete tool error result"));
    };
    assert_eq!(result.is_error, Some(true), "ToolError sets is_error = true");
    let text: String = result.content.iter().filter_map(|block| block.as_text()).map(|block| block.text.as_str()).collect();
    match expected_next {
        Some(next) => assert!(text.contains(&format!("\nnext: {next}")), "tool error includes next guidance: {text}"),
        None => assert!(!text.contains("\nnext:"), "tool error omits next guidance when None: {text}"),
    }
    Ok(())
}

#[test]
fn fail_refuse_and_stdio_exit_codes_follow_contract() {
    let original = ErrorData::invalid_params("bad arg", None);
    assert_eq!(refuse(ServiceError::McpError(original)).code, ErrorCode::INVALID_PARAMS, "refuse preserves McpError");
    assert_eq!(refuse(ServiceError::UnexpectedResponse).code, ErrorCode::INTERNAL_ERROR, "refuse converts non-McpError via fail");
    assert_eq!(fail(io::Error::other("boom")).code, ErrorCode::INTERNAL_ERROR, "fail produces INTERNAL_ERROR");
    assert_eq!(Next::Method("resources/list").to_string(), ListResourcesRequestMethod::VALUE, "Method next prints method name");

    let attachment_err = StdioError::Attachment { attachment: Attachment::Terminal, source: io::Error::from(io::ErrorKind::PermissionDenied) };
    assert_eq!(ExitCode::from(attachment_err), ExitCode::NoPerm, "Attachment delegates to io::Error ExitCode");
    let router_err = StdioError::Router(RouterError::RequestState);
    assert_eq!(ExitCode::from(router_err), ExitCode::Software, "Router StdioError maps to Software");
}
