// cspell:words dechunks thiserror
//! HTTP messages relayed between a client and an upstream server: the shared
//! response type and the hop-by-hop cleanup each relayed request and response
//! needs.
use std::{
    collections::HashSet,
    pin::Pin,
    task::{Context, Poll, ready},
};

use http_body_util::{Either, Full};
use hyper::{
    HeaderMap, Method, Request, Response, StatusCode, Version,
    body::{Body, Bytes, Frame, Incoming, SizeHint},
    header::{
        CONNECTION, CONTENT_LENGTH, HeaderName, HeaderValue, InvalidHeaderName, PROXY_AUTHENTICATE,
        PROXY_AUTHORIZATION, TE, TRAILER, TRANSFER_ENCODING, UPGRADE,
    },
};

/// Either an error Airlock wrote itself or the upstream's streamed response.
pub(crate) type ProxyResponse = Response<Either<Full<Bytes>, RelayBody>>;

#[derive(Debug, thiserror::Error)]
pub(crate) enum MessageError {
    #[error("unsupported request version")]
    Version,
    #[error("unsupported request transfer coding")]
    RequestCoding,
    #[error("malformed request Connection header")]
    RequestConnection(#[source] InvalidHeaderName),
    #[error("request Connection header nominates Early-Data")]
    EarlyDataNomination,
    #[error("informational upstream response")]
    Informational,
    #[error("unsupported upstream framing")]
    Framing,
    #[error("malformed upstream Connection header")]
    ResponseConnection(#[source] InvalidHeaderName),
}

pub(crate) fn prepare_request(
    mut request: Request<Incoming>,
) -> Result<Request<RelayBody>, MessageError> {
    if request.version() != Version::HTTP_11 {
        return Err(MessageError::Version);
    }
    let supported_coding = supported_transfer_encoding(request.headers());
    let accepts_trailers = request.headers().get_all(TE).iter().any(|value| {
        value
            .as_bytes()
            .split(|byte| *byte == b',')
            .any(|token| token.trim_ascii().eq_ignore_ascii_case(b"trailers"))
    });
    let stripped =
        strip_hop_by_hop(request.headers_mut()).map_err(MessageError::RequestConnection)?;
    // RFC 8470 §5.1 forbids removing Early-Data when forwarding a request.
    if stripped.contains(&HeaderName::from_static("early-data")) {
        return Err(MessageError::EarlyDataNomination);
    }
    if !supported_coding {
        return Err(MessageError::RequestCoding);
    }
    if accepts_trailers {
        request
            .headers_mut()
            .insert(TE, HeaderValue::from_static("trailers"));
        request
            .headers_mut()
            .insert(CONNECTION, HeaderValue::from_static("TE"));
    }
    Ok(request.map(|inner| RelayBody {
        inner,
        stripped,
        representation_length: false,
    }))
}

pub(crate) fn prepare_response(
    mut response: Response<Incoming>,
    method: &Method,
    accepts_trailers: bool,
) -> Result<Response<RelayBody>, MessageError> {
    if response.status().is_informational() {
        return Err(MessageError::Informational);
    }
    // Stripping chunked framing while retaining Content-Length would put the client out of sync.
    if !supported_transfer_encoding(response.headers())
        || (response.headers().contains_key(TRANSFER_ENCODING)
            && response.headers().contains_key(CONTENT_LENGTH))
    {
        return Err(MessageError::Framing);
    }
    let stripped =
        strip_hop_by_hop(response.headers_mut()).map_err(MessageError::ResponseConnection)?;
    response.headers_mut().remove(TRANSFER_ENCODING);
    // 204 forbids Content-Length; HEAD and 304 lengths describe the representation.
    if method != Method::HEAD
        && !matches!(
            response.status(),
            StatusCode::NO_CONTENT | StatusCode::NOT_MODIFIED
        )
    {
        // Hyper’s HTTP/1 encoder needs chunked framing and sends only declared trailers to clients that advertise TE: trailers.
        if response.version() == Version::HTTP_2
            && (accepts_trailers || response.headers().contains_key(TRAILER))
        {
            response.headers_mut().remove(CONTENT_LENGTH);
            response
                .headers_mut()
                .insert(TRANSFER_ENCODING, HeaderValue::from_static("chunked"));
        } else if let Some(length) = response.body().size_hint().exact() {
            response.headers_mut().insert(CONTENT_LENGTH, length.into());
        }
    }
    let representation_length = response.status() == StatusCode::NOT_MODIFIED
        && response.headers().contains_key(CONTENT_LENGTH);
    Ok(response.map(|inner| RelayBody {
        inner,
        stripped,
        representation_length,
    }))
}

fn supported_transfer_encoding(headers: &HeaderMap<HeaderValue>) -> bool {
    let mut values = headers.get_all(TRANSFER_ENCODING).iter();
    match values.next() {
        None => true,
        Some(value) => {
            // Hyper only dechunks: accepting another coding would lose its
            // metadata when the hop-by-hop headers are stripped.
            value
                .as_bytes()
                .trim_ascii()
                .eq_ignore_ascii_case(b"chunked")
                && values.next().is_none()
        }
    }
}

fn field_names(
    headers: &HeaderMap,
    field: HeaderName,
) -> impl Iterator<Item = Result<HeaderName, InvalidHeaderName>> {
    headers
        .get_all(field)
        .iter()
        .flat_map(|value| value.as_bytes().split(|&b| b == b','))
        .map(<[u8]>::trim_ascii)
        .filter(|token| !token.is_empty())
        .map(HeaderName::from_bytes)
}

fn strip_hop_by_hop(headers: &mut HeaderMap) -> Result<HashSet<HeaderName>, InvalidHeaderName> {
    let mut stripped: HashSet<_> = field_names(headers, CONNECTION).collect::<Result<_, _>>()?;
    stripped.extend([
        CONNECTION,
        HeaderName::from_static("keep-alive"),
        HeaderName::from_static("proxy-connection"),
        PROXY_AUTHENTICATE,
        PROXY_AUTHORIZATION,
        TE,
        TRANSFER_ENCODING,
        UPGRADE,
    ]);
    for name in &stripped {
        // Keep validated chunked framing for HTTP/1 requests, including GET/HEAD.
        if name != TRANSFER_ENCODING {
            headers.remove(name);
        }
    }
    stripped.insert(TRAILER);
    let declarations: Vec<_> = field_names(headers, TRAILER)
        .filter_map(Result::ok)
        .filter(|name| !stripped.contains(name))
        .collect();
    headers.remove(TRAILER);
    for name in declarations {
        headers.append(TRAILER, HeaderValue::from(name));
    }
    Ok(stripped)
}

pub(crate) struct RelayBody {
    inner: Incoming,
    stripped: HashSet<HeaderName>,
    // Hyper drops a 304's explicit length for an already-ended body. Offer an
    // unknown-length stream instead; the status still suppresses all body bytes.
    representation_length: bool,
}

impl Body for RelayBody {
    type Data = Bytes;
    type Error = hyper::Error;

    fn is_end_stream(&self) -> bool {
        !self.representation_length && self.inner.is_end_stream()
    }
    fn size_hint(&self) -> SizeHint {
        if self.representation_length {
            SizeHint::default()
        } else {
            self.inner.size_hint()
        }
    }
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, hyper::Error>>> {
        let mut frame = ready!(Pin::new(&mut self.inner).poll_frame(cx));
        if let Some(Ok(frame)) = &mut frame
            && let Some(trailers) = frame.trailers_mut()
        {
            for name in &self.stripped {
                trailers.remove(name);
            }
            if trailers.is_empty() {
                return Poll::Ready(None);
            }
        }
        Poll::Ready(frame)
    }
}

#[tokio::test]
async fn malformed_connection_names_keep_the_parse_error_in_both_directions() {
    use std::error::Error;

    /// Parse a request with a malformed `Connection` name through Hyper, so
    /// both directions get a real `Incoming` body; the response row reuses
    /// that empty body and the request's headers.
    async fn malformed_connection_request() -> Request<Incoming> {
        use hyper::{server::conn::http1, service::service_fn};
        use hyper_util::rt::TokioIo;
        use std::{cell::OnceCell, convert::Infallible};

        let wire = b"GET / HTTP/1.1\r\nConnection: invalid name\r\n\r\n";
        let io = tokio::io::join(wire.as_slice(), tokio::io::sink());
        let received = OnceCell::new();
        let service = service_fn(|request| {
            received.set(request).unwrap();
            std::future::ready(Ok::<_, Infallible>(Response::new(Full::new(Bytes::new()))))
        });
        http1::Builder::new()
            .half_close(true)
            .serve_connection(TokioIo::new(io), service)
            .await
            .unwrap();
        received.into_inner().expect("parsed request")
    }

    for direction in ["request", "response"] {
        let request = malformed_connection_request().await;
        let error = match direction {
            "request" => prepare_request(request).err(),
            _ => {
                let (parts, body) = request.into_parts();
                let mut response = Response::new(body);
                *response.headers_mut() = parts.headers;
                prepare_response(response, &parts.method, false).err()
            }
        }
        .expect("malformed Connection accepted");
        assert!(
            matches!(
                (direction, &error),
                ("request", MessageError::RequestConnection(_))
                    | ("response", MessageError::ResponseConnection(_))
            ),
            "{direction}: {error:?}"
        );
        assert!(
            error
                .source()
                .is_some_and(|cause| cause.is::<InvalidHeaderName>()),
            "{direction}: {error}"
        );
    }
}
