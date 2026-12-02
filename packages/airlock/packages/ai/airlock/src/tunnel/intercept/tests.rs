//! Leaf renewal and default-port forwarding without a privileged listener.
mod exchange;

use super::*;
use crate::ca::{RuntimeBase, init};
use hyper::{Request, header::HOST};

#[test]
fn cached_leaf_renews_before_expiry_until_ca_expires() {
    let Some(root) = crate::private_root::trusted_root() else {
        return;
    };
    let base = RuntimeBase::home(root.path().into()).unwrap();
    let instance = "selected".parse().unwrap();
    let certificate = init(&base, &instance).unwrap();
    let authority = Authority::open(&base, &instance).unwrap();
    let crate::ca::Validity { start, end } = authority.validity;
    let host = "selected.test";
    let policy = Interceptor::new(
        authority,
        [(host.to_owned(), [443].into())].into(),
        Some(&certificate),
    )
    .unwrap();
    let now = start + Duration::days(1);
    let first = policy.leaf_at(host, now).unwrap();
    assert!(Arc::ptr_eq(
        &first,
        &policy.leaf_at(host, now + Duration::days(5)).unwrap()
    ));
    assert!(!Arc::ptr_eq(
        &first,
        &policy.leaf_at(host, now + Duration::days(6)).unwrap()
    ));
    assert!(matches!(
        policy.leaf_at("other.test", now),
        Err(ExchangeError::Name)
    ));
    let last = policy.leaf_at(host, end - Duration::days(2)).unwrap();
    assert_eq!(
        policy.destinations[host]
            .leaf
            .lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .not_after,
        end
    );
    assert!(Arc::ptr_eq(
        &last,
        &policy.leaf_at(host, end - Duration::hours(1)).unwrap()
    ));
    for time in [start, end] {
        assert!(matches!(
            policy.leaf_at(host, time),
            Err(ExchangeError::Expired)
        ));
    }
}
#[test]
fn preserve_default_port_spelling_of_host_or_absolute_authority() {
    for (uri, header, expected) in [
        ("/path", "Example.test", "Example.test"),
        ("/path", "Example.test:443", "Example.test:443"),
        (
            "https://EXAMPLE.test:443/path",
            "example.test",
            "EXAMPLE.test:443",
        ),
        (
            "https://EXAMPLE.test/path",
            "example.test:443",
            "EXAMPLE.test",
        ),
    ] {
        let request = Request::builder()
            .uri(uri)
            .header(HOST, header)
            .body(())
            .unwrap();
        assert_eq!(
            http::validated_authority(&request, "example.test", 443)
                .unwrap()
                .as_str(),
            expected
        );
    }
}

#[test]
fn malformed_host_keeps_the_parse_cause() {
    use http::InnerError;
    let reject = |bytes: &[u8]| {
        let request = Request::builder()
            .uri("/")
            .header(HOST, bytes)
            .body(())
            .unwrap();
        http::validated_authority(&request, "example.test", 443).unwrap_err()
    };
    assert!(matches!(reject(b"\xff"), InnerError::Header(_)));
    assert!(matches!(reject(b"["), InnerError::Authority(_)));
    assert!(matches!(
        reject(b"example.test:zero"),
        InnerError::Target(crate::http::authority::TargetError::NotDecimalPort)
    ));
}
