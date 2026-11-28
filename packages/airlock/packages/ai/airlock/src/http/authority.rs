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
pub(crate) enum TargetError {
    #[error("expected a bare authority without credentials")]
    NotBareAuthority,
    #[error("expected a decimal port")]
    NotDecimalPort,
    #[error("expected a port between 1 and 65535")]
    PortRange {
        #[source]
        source: ParseIntError,
    },
    #[error("expected an IPv6 address inside brackets")]
    InvalidIpv6 {
        #[source]
        source: AddrParseError,
    },
    #[error("invalid DNS name")]
    InvalidName,
}

impl ConnectTarget {
    pub(crate) fn into_parts(self) -> (Host, u16) {
        (self.host, self.port.get())
    }

    /// Check the request URI before upstream can resolve a name or open a socket.
    pub(crate) fn parse(uri: &Uri) -> Result<Self, TargetError> {
        let authority = bare_authority(uri).ok_or(TargetError::NotBareAuthority)?;
        Ok(Self {
            port: decimal_port(authority)?,
            host: Host::parse(authority.host())?,
        })
    }
}

/// `host()` omits credentials. Check the full URI before accepting its host.
fn bare_authority(uri: &Uri) -> Option<&Authority> {
    if uri.scheme().is_some() || uri.path_and_query().is_some() {
        return None;
    }
    uri.authority()
        .filter(|authority| !authority.as_str().contains('@'))
}

/// `port_u16()` accepts a leading plus sign, which CONNECT refuses.
fn decimal_port(authority: &Authority) -> Result<NonZeroU16, TargetError> {
    let port = authority.as_str()[authority.host().len()..]
        .strip_prefix(':')
        .filter(|port| !port.is_empty() && port.bytes().all(|byte| byte.is_ascii_digit()))
        .ok_or(TargetError::NotDecimalPort)?;
    port.parse()
        .map_err(|source| TargetError::PortRange { source })
}

impl Host {
    /// Brackets require an IPv6 literal; do not retry their contents as a DNS name.
    fn parse(host: &str) -> Result<Self, TargetError> {
        if let Some(literal) = bracket_contents(host) {
            let address = literal
                .parse::<Ipv6Addr>()
                .map_err(|source| TargetError::InvalidIpv6 { source })?;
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

/// Return the literal that must parse as IPv6, or None for an ordinary host.
fn bracket_contents(host: &str) -> Option<&str> {
    host.strip_prefix('[')?.strip_suffix(']')
}

/// Count the trailing dot toward the length limit but not as an empty label.
fn valid_dns_name(name: &str) -> bool {
    name.len() <= MAX_DNS_NAME_BYTES
        && name
            .strip_suffix('.')
            .unwrap_or(name)
            .split('.')
            .all(valid_dns_label)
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
    fn dns_names_keep_the_root_dot_and_obey_both_length_limits() {
        let label = "a".repeat(63);
        let boundary = format!("{label}.{label}.{label}.{}.", "b".repeat(60));
        for (case, name, expected) in [
            (
                "preserve absolute name at both limits",
                boundary.to_uppercase(),
                Some(boundary.as_str()),
            ),
            (
                "count the root dot in the name limit",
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
