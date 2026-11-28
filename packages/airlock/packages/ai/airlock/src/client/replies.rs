//! Both drivers send the same status, headers and body for the same case.
//! Each driver handles its own protocol framing.
use crate::tunnel::PrepareError;
use hyper::{
    Method, Response, StatusCode, Uri,
    body::Bytes,
    header::{ALLOW, CONTENT_TYPE, HeaderValue},
};

/// Responses Airlock sends itself, rather than relaying bytes from upstream.
pub(super) enum Reply {
    Healthy,
    NotFound,
    GetRequired,
    TunnelAccepted,
    TunnelClosed,
    PrepareFailed(PrepareError),
}

impl Reply {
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
            Self::Healthy => (StatusCode::OK, "ok\n"),
            Self::NotFound => (StatusCode::NOT_FOUND, "not found\n"),
            Self::GetRequired => {
                response
                    .headers_mut()
                    .insert(ALLOW, HeaderValue::from_static("GET"));
                (StatusCode::METHOD_NOT_ALLOWED, "GET required\n")
            }
            Self::TunnelAccepted => (StatusCode::OK, ""),
            Self::TunnelClosed => (
                StatusCode::INTERNAL_SERVER_ERROR,
                "tunnel connection closed\n",
            ),
            Self::PrepareFailed(error) => match error {
                PrepareError::InvalidTarget { .. } => {
                    (StatusCode::BAD_REQUEST, "malformed CONNECT target\n")
                }
                PrepareError::Connect { .. } => {
                    (StatusCode::BAD_GATEWAY, "upstream connection failed\n")
                }
                PrepareError::TimedOut { .. } => (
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
                PrepareError::InvalidTarget {
                    source: TargetError::NotBareAuthority,
                },
                StatusCode::BAD_REQUEST,
                "malformed CONNECT target\n",
            ),
            (
                PrepareError::Connect {
                    source: UpstreamError::Dial {
                        source: io::Error::other("private dial detail"),
                    },
                },
                StatusCode::BAD_GATEWAY,
                "upstream connection failed\n",
            ),
            (
                PrepareError::TimedOut { source: elapsed },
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
