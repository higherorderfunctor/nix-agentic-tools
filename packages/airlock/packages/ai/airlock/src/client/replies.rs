//! Both drivers send the same status, headers and body for the same case.
//! Each driver handles its own protocol framing.
use crate::tunnel::intercept::http::InnerError;
use crate::{forward::ForwardError, http::message::MessageError, tunnel::PrepareError};
use hyper::{
    Method, Response, StatusCode, Uri,
    body::Bytes,
    header::{ALLOW, CONTENT_TYPE, HeaderValue},
};

/// Responses Airlock sends itself, rather than relaying bytes from upstream.
pub(crate) enum Reply {
    Healthy,
    NotFound,
    GetRequired,
    TunnelAccepted,
    SelectedTunnelUnavailable,
    TunnelClosed,
    PrepareFailed(PrepareError),
    ForwardFailed(ForwardError),
    InnerFailed(InnerError),
}

impl Reply {
    pub(crate) fn proxy_response(self) -> crate::http::message::ProxyResponse {
        self.response()
            .map(|body| http_body_util::Either::Left(http_body_util::Full::new(body)))
    }

    /// Select a reply for a request to Airlock rather than an upstream host.
    pub(super) fn route(method: &Method, uri: &Uri) -> Self {
        if uri.path() != "/health" {
            Self::NotFound
        } else if method != Method::GET {
            Self::GetRequired
        } else {
            Self::Healthy
        }
    }

    pub(super) fn opens_tunnel(&self) -> bool {
        matches!(self, Self::TunnelAccepted)
    }

    /// Build the public response without putting diagnostic causes on the wire.
    pub(super) fn response(self) -> Response<Bytes> {
        let mut response = Response::new(Bytes::new());
        let (status, text) = match self {
            Self::InnerFailed(
                InnerError::Destination
                | InnerError::Header(_)
                | InnerError::Authority(_)
                | InnerError::Target(_)
                | InnerError::ForwardedHost(_),
            ) => (
                StatusCode::BAD_REQUEST,
                "inner request must match CONNECT destination\n",
            ),
            Self::Healthy => (StatusCode::OK, "ok\n"),
            Self::NotFound => (StatusCode::NOT_FOUND, "not found\n"),
            Self::GetRequired => {
                response
                    .headers_mut()
                    .insert(ALLOW, HeaderValue::from_static("GET"));
                (StatusCode::METHOD_NOT_ALLOWED, "GET required\n")
            }
            Self::SelectedTunnelUnavailable => {
                (StatusCode::FORBIDDEN, "selected tunnel unavailable\n")
            }
            Self::TunnelAccepted => (StatusCode::OK, ""),
            Self::TunnelClosed => (
                StatusCode::INTERNAL_SERVER_ERROR,
                "tunnel connection closed\n",
            ),

            Self::ForwardFailed(ForwardError::Target(_)) => {
                (StatusCode::BAD_REQUEST, "malformed HTTP proxy target\n")
            }
            Self::ForwardFailed(
                ForwardError::Connect(_) | ForwardError::Handshake(_) | ForwardError::TimedOut(_),
            ) => (StatusCode::BAD_GATEWAY, "upstream connect failed\n"),
            Self::ForwardFailed(ForwardError::Request(_))
            | Self::InnerFailed(InnerError::Upstream(_)) => {
                (StatusCode::BAD_GATEWAY, "upstream request failed\n")
            }
            Self::InnerFailed(InnerError::Message(MessageError::Version)) => (
                StatusCode::HTTP_VERSION_NOT_SUPPORTED,
                "HTTP/1.1 requests are required\n",
            ),
            Self::ForwardFailed(ForwardError::Message(message))
            | Self::InnerFailed(InnerError::Message(message)) => match message {
                MessageError::Version => (
                    StatusCode::HTTP_VERSION_NOT_SUPPORTED,
                    "HTTP/1.1 absolute-form requests are required\n",
                ),
                MessageError::RequestCoding => (
                    StatusCode::BAD_REQUEST,
                    "unsupported request transfer coding\n",
                ),
                MessageError::RequestConnection(_) | MessageError::EarlyDataNomination => {
                    (StatusCode::BAD_REQUEST, "malformed Connection header\n")
                }
                MessageError::Informational => (
                    StatusCode::BAD_GATEWAY,
                    "upstream informational responses are unsupported\n",
                ),
                MessageError::Framing => {
                    (StatusCode::BAD_GATEWAY, "unsupported upstream framing\n")
                }
                MessageError::ResponseConnection(_) => (
                    StatusCode::BAD_GATEWAY,
                    "malformed upstream Connection header\n",
                ),
            },
            Self::PrepareFailed(error) => match error {
                PrepareError::InvalidTarget(_) => {
                    (StatusCode::BAD_REQUEST, "malformed CONNECT target\n")
                }
                PrepareError::Connect(_) => {
                    (StatusCode::BAD_GATEWAY, "upstream connection failed\n")
                }
                PrepareError::TimedOut(_) => (
                    StatusCode::GATEWAY_TIMEOUT,
                    "upstream connection timed out\n",
                ),
            },
        };
        *response.status_mut() = status;
        if !text.is_empty() {
            response.headers_mut().insert(
                CONTENT_TYPE,
                HeaderValue::from_static("text/plain; charset=utf-8"),
            );
            *response.body_mut() = Bytes::from_static(text.as_bytes());
        }
        response
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{http::authority::TargetError, upstream::UpstreamError};
    use std::{future::pending, io, time::Duration};

    #[tokio::test(start_paused = true)]
    async fn preparation_causes_stay_out_of_public_replies() {
        let elapsed = tokio::time::timeout(Duration::ZERO, pending::<()>())
            .await
            .unwrap_err();
        for (error, status, body) in [
            (
                TargetError::NotBareAuthority.into(),
                StatusCode::BAD_REQUEST,
                "malformed CONNECT target\n",
            ),
            (
                UpstreamError::Dial(io::Error::other("private dial detail")).into(),
                StatusCode::BAD_GATEWAY,
                "upstream connection failed\n",
            ),
            (
                elapsed.into(),
                StatusCode::GATEWAY_TIMEOUT,
                "upstream connection timed out\n",
            ),
        ] {
            let response = Reply::PrepareFailed(error).response();
            assert_eq!(
                (response.status(), response.body().as_ref()),
                (status, body.as_bytes()),
                "{status}"
            );
        }
    }
}
