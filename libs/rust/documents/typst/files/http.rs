use core::any::Any;
use core::convert::identity;
use core::error::Error;
use std::error::Report;
use std::io::{self, ErrorKind, Read};

use opentelemetry_semantic_conventions::attribute::{ERROR_TYPE, EXCEPTION_MESSAGE, HTTP_REQUEST_METHOD, HTTP_RESPONSE_STATUS_CODE, OTEL_STATUS_CODE, URL_FULL};
use reqwest::StatusCode;
use reqwest::blocking::{Client, Request, Response};
use tracing::Span;
use tracing::field::{self, Empty};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Downloader(pub Client);

#[derive(Debug)]
pub struct Download {
    pub mut(self) response: Response,
    pub mut(self) transferred: usize,
    span: Span,
}

impl Downloader {
    pub fn request(&self, request: Request) -> io::Result<Download> {
        let span = tracing::info_span!(
            "request",
            otel.name = request.method().as_str(),
            otel.kind = "client",
            { OTEL_STATUS_CODE } = Empty,
            { HTTP_REQUEST_METHOD } = request.method().as_str(),
            { URL_FULL } = request.url().as_str(),
            { HTTP_RESPONSE_STATUS_CODE } = Empty,
            { ERROR_TYPE } = Empty,
            { EXCEPTION_MESSAGE } = Empty
        );
        span.in_scope(|| self.0.execute(request))
            .inspect(|response| {
                span.record(HTTP_RESPONSE_STATUS_CODE, response.status().as_u16());
            })
            .and_then(Response::error_for_status)
            .map_err(transport_error)
            .inspect_err(|error| record_failure(&span, error))
            .map(|response| Download { span, response, transferred: 0 })
    }

    fn get(&self, url: &str) -> io::Result<(Option<usize>, Download)> {
        let body = self.request(self.0.get(url).build().map_err(transport_error)?)?;
        Ok((body.response.content_length().and_then(|length| usize::try_from(length).ok()), body))
    }
}

impl typst_kit::downloader::Downloader for Downloader {
    fn stream(&self, _key: &dyn Any, url: &str) -> io::Result<(Option<usize>, Box<dyn Read>)> {
        let (length, body) = self.get(url)?;
        Ok((length, Box::new(body)))
    }

    fn download(&self, _key: &dyn Any, url: &str) -> io::Result<Vec<u8>> {
        let (length, mut body) = self.get(url)?;
        let mut bytes = Vec::new();
        bytes
            .try_reserve_exact(length.unwrap_or_default())
            .map_err(io::Error::other)
            .inspect_err(|error| record_failure(&body.span, error))?;
        body.read_to_end(&mut bytes)?;
        Ok(bytes)
    }
}

impl Read for Download {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.span
            .in_scope(|| self.response.read(buf))
            .map_err(|error| error.downcast::<reqwest::Error>().map_or_else(identity, transport_error))
            .inspect(|&size| self.transferred = self.transferred.saturating_add(size))
            .inspect_err(|error| record_failure(&self.span, error))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn record_failure(span: &Span, error: &io::Error) {
    let status = error.get_ref().and_then(|source| source.downcast_ref::<reqwest::Error>()).and_then(reqwest::Error::status);
    match status {
        Some(status) => span.record(ERROR_TYPE, status.as_str()),
        None => span.record(ERROR_TYPE, field::debug(error.kind())),
    }
    .record(OTEL_STATUS_CODE, "error")
    .record(EXCEPTION_MESSAGE, field::display(Report::new(error)));
}

fn transport_error(error: reqwest::Error) -> io::Error {
    let kind = match error.status() {
        Some(StatusCode::NOT_FOUND) => ErrorKind::NotFound,
        Some(_) => ErrorKind::Other,
        None if error.is_timeout() => ErrorKind::TimedOut,
        None => <dyn Error>::sources(&error)
            .find_map(|cause| cause.downcast_ref::<io::Error>())
            .map(io::Error::kind)
            .filter(|kind| *kind != ErrorKind::NotFound)
            .unwrap_or(ErrorKind::Other),
    };
    io::Error::new(kind, error)
}
