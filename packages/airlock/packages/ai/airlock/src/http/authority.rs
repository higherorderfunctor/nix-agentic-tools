// cspell:words thiserror
//! Parse a URI authority: the `host:port` part of a URL, such as
//! `example.com:443` in `https://example.com:443/path`. A CONNECT request's
//! target is a bare authority (RFC 9110, section 9.3.6).
//!
//! Tunnel preparation gets a lowercase DNS name or a parsed IP address:
//!
//! - DNS names of letters, digits and hyphens: `example.com:443`, or the
//!   absolute form `example.com.:443`
//! - IPv4 addresses: `192.0.2.1:443`
//! - IPv6 addresses in brackets: `[2001:db8::1]:443`
//!
//! Refused: credentials (`user@host:443`), unbracketed or non-IPv6 bracket
//! contents (`[192.0.2.1]:443`, zone IDs), a signed port (`host:+443`), and
//! port 0 or above 65535.
use std::{
    net::{AddrParseError, IpAddr, Ipv4Addr, Ipv6Addr},
    num::{NonZeroU16, ParseIntError},
};

use hyper::{Uri, http::uri::Authority};
use thiserror::Error;

const MAX_DNS_LABEL_BYTES: usize = 63;
const MAX_DNS_NAME_BYTES: usize = 253;

/// The checked destination that tunnel preparation passes to the upstream dialer.
pub(crate) struct ConnectTarget {
    host: Host,
    port: NonZeroU16,
}

/// Only names need a resolver slot; address literals are ready to dial.
pub(crate) enum Host {
    Address(IpAddr),
    Name(String),
}

/// Why the request URI cannot identify a CONNECT destination.
#[derive(Debug, Error)]
pub enum TargetError {
    #[error("expected a bare authority without credentials")]
    NotBareAuthority,
    #[error("expected an absolute HTTP target")]
    NotHttpTarget,
    #[error("expected a decimal port")]
    NotDecimalPort,
    #[error(transparent)]
    PortRange(#[from] ParseIntError),
    #[error(transparent)]
    InvalidIpv6(#[from] AddrParseError),
    #[error("invalid DNS name")]
    InvalidName,
}

impl ConnectTarget {
    /// Exact DNS policy ignores a trailing root dot; dialing still preserves it.
    pub(crate) fn dns_destination(&self) -> Option<(&str, u16)> {
        match &self.host {
            Host::Name(name) => Some((name.trim_end_matches('.'), self.port.get())),
            Host::Address(_) => None,
        }
    }

    pub(crate) fn into_parts(self) -> (Host, u16) {
        (self.host, self.port.get())
    }

    /// Check the request URI before upstream can resolve a name or open a socket.
    pub(crate) fn parse(uri: &Uri) -> Result<Self, TargetError> {
        if uri.scheme().is_some() || uri.path_and_query().is_some() {
            return Err(TargetError::NotBareAuthority);
        }
        Self::from_authority(uri.authority().ok_or(TargetError::NotBareAuthority)?, None)
    }

    pub(crate) fn http(uri: &Uri) -> Result<(&Authority, Self), TargetError> {
        let authority = uri
            .authority()
            .filter(|_| uri.scheme_str() == Some("http"))
            .ok_or(TargetError::NotHttpTarget)?;
        Ok((
            authority,
            Self::from_authority(authority, NonZeroU16::new(80))?,
        ))
    }

    pub(crate) fn from_authority(
        authority: &Authority,
        default: Option<NonZeroU16>,
    ) -> Result<Self, TargetError> {
        if authority.as_str().contains('@') {
            return Err(TargetError::NotBareAuthority);
        }
        Ok(Self {
            port: decimal_port(authority, default)?,
            host: Host::parse(authority.host())?,
        })
    }
}

fn decimal_port(
    authority: &Authority,
    default: Option<NonZeroU16>,
) -> Result<NonZeroU16, TargetError> {
    let suffix = &authority.as_str()[authority.host().len()..];
    if suffix.is_empty() {
        return default.ok_or(TargetError::NotDecimalPort);
    }
    let port = suffix
        .strip_prefix(':')
        .filter(|port| !port.is_empty() && port.bytes().all(|byte| byte.is_ascii_digit()))
        .ok_or(TargetError::NotDecimalPort)?;
    Ok(port.parse()?)
}

impl Host {
    /// Brackets require an IPv6 literal; do not retry their contents as a DNS name.
    fn parse(host: &str) -> Result<Self, TargetError> {
        if let Some(literal) = host
            .strip_prefix('[')
            .and_then(|rest| rest.strip_suffix(']'))
        {
            let address = literal.parse::<Ipv6Addr>()?;
            return Ok(Self::Address(address.into()));
        }
        if let Ok(address) = host.parse::<Ipv4Addr>() {
            return Ok(Self::Address(address.into()));
        }
        if !valid_dns_name(host) {
            return Err(TargetError::InvalidName);
        }
        Ok(Self::Name(host.to_ascii_lowercase()))
    }
}

/// The presentation limit excludes the optional trailing root dot.
fn valid_dns_name(name: &str) -> bool {
    let name = name.strip_suffix('.').unwrap_or(name);
    name.len() <= MAX_DNS_NAME_BYTES && name.split('.').all(valid_dns_label)
}

/// A label may contain hyphens, but both ends must be letters or digits.
fn valid_dns_label(label: &str) -> bool {
    let bytes = label.as_bytes();
    bytes.len() <= MAX_DNS_LABEL_BYTES
        && bytes.first().is_some_and(u8::is_ascii_alphanumeric)
        && bytes.last().is_some_and(u8::is_ascii_alphanumeric)
        && bytes
            .iter()
            .all(|byte| byte.is_ascii_alphanumeric() || *byte == b'-')
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_port_and_implicit_path_targets_are_valid() {
        for (uri, expected) in [
            ("http://example.test", "example.test"),
            ("http://example.test?query=1", "example.test"),
            ("http://[::1]/", "::1"),
        ] {
            let (_, checked) = ConnectTarget::http(&uri.parse().unwrap()).unwrap();
            let (host, port) = checked.into_parts();
            assert_eq!(
                match host {
                    Host::Name(name) => name,
                    Host::Address(ip) => ip.to_string(),
                },
                expected
            );
            assert_eq!(port, 80);
        }
    }

    #[test]
    fn dns_names_keep_the_root_dot_and_obey_both_length_limits() {
        let label = "a".repeat(63);
        let boundary = format!("{label}.{label}.{label}.{}.", "b".repeat(61));
        for (case, name, expected) in [
            (
                "preserve absolute name at both limits",
                boundary.to_uppercase(),
                Some(boundary.as_str()),
            ),
            (
                "bare name at the limit",
                boundary.trim_end_matches('.').to_owned(),
                Some(boundary.trim_end_matches('.')),
            ),
            (
                "enforce the name limit without the root dot",
                format!("{}c.", boundary.trim_end_matches('.')),
                None,
            ),
            (
                "enforce the label limit even in a short name",
                format!("{label}x"),
                None,
            ),
        ] {
            let uri = format!("{name}:443").parse().unwrap();
            match (ConnectTarget::parse(&uri), expected) {
                (
                    Ok(ConnectTarget {
                        host: Host::Name(host),
                        ..
                    }),
                    Some(expected),
                ) => assert_eq!(host, expected, "{case}"),
                (Err(TargetError::InvalidName), None) => (),
                _ => panic!("{case}"),
            }
        }
    }
}
