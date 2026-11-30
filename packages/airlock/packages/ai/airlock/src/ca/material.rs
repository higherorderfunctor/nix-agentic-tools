// cspell:words RGRP RUSR rustix RWXG RWXO WUSR Zeroizing
//! Generate and publish a new pair, or validate an existing pair for reuse.

use std::path::Path;

use rcgen::{
    BasicConstraints, CertificateParams, DistinguishedName, DnType, IsCa, KeyPair, KeyUsagePurpose,
};
use rustix::fs::Mode;
use time::{Duration, OffsetDateTime};
use x509_parser::{certificate::X509Certificate, parse_x509_certificate};
use zeroize::Zeroizing;

use super::{Authority, CA_CERTIFICATE, CA_KEY, CaError, PemLabel, Validity};
use crate::fs::{ExistingFile, PrivateDirectory};

const CA_NAME: &str = "airlock local CA";
// A CA serves the session that uses its directory, and a new directory gets a
// new CA; a year outlasts that session without minting a long-lived root.
const CA_VALIDITY: Duration = Duration::days(365);
const CERTIFICATE_MODE: Mode = KEY_MODE.union(Mode::RGRP).union(Mode::ROTH);
pub(crate) const CLOCK_SKEW: Duration = Duration::hours(1);
const KEY_MODE: Mode = Mode::RUSR.union(Mode::WUSR);

/// Publish the key before the certificate. If the certificate cannot be
/// published, remove the key created by this call (best effort: the publish
/// error is returned even if that removal fails).
pub(super) fn create(directory: &PrivateDirectory) -> Result<(), CaError> {
    let (certificate, key) = generate(directory.path())?;
    directory.publish(CA_KEY, KEY_MODE, key.as_bytes())?;
    directory
        .publish(CA_CERTIFICATE, CERTIFICATE_MODE, certificate.as_bytes())
        .inspect_err(|_| {
            let _ = directory.remove(CA_KEY);
        })?;
    Ok(())
}

/// Make a self-signed CA pair for `create` to publish in `directory`.
fn generate(directory: &Path) -> Result<(String, Zeroizing<String>), CaError> {
    let generation_failed = |source| CaError::GenerationFailed {
        path: directory.to_owned(),
        source,
    };
    let key = Zeroizing::new(KeyPair::generate().map_err(generation_failed)?);
    let now = OffsetDateTime::now_utc();
    let mut parameters = CertificateParams::default();
    parameters.distinguished_name = DistinguishedName::new();
    parameters
        .distinguished_name
        .push(DnType::CommonName, CA_NAME);
    parameters.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
    parameters.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign];
    parameters.not_before = now - CLOCK_SKEW;
    parameters.not_after = now + CA_VALIDITY;

    let certificate = parameters.self_signed(&*key).map_err(generation_failed)?;
    Ok((certificate.pem(), Zeroizing::new(key.serialize_pem())))
}

/// Retain the signing key and certificate only after checking the opened pair.
pub(super) fn validate(
    certificate_path: &Path,
    certificate: &ExistingFile,
    key_path: &Path,
    key: &ExistingFile,
) -> Result<Authority, CaError> {
    check_key_permissions(key_path, key.mode)?;
    let key_der = Zeroizing::new(read_pem_block(key_path, &key.bytes, PemLabel::PrivateKey)?);
    let key = parse_private_key(key_path, &key_der)?;
    let certificate_der =
        read_pem_block(certificate_path, &certificate.bytes, PemLabel::Certificate)?;
    let certificate = parse_complete_certificate(certificate_path, &certificate_der)?;
    check_self_issued(certificate_path, &certificate)?;
    check_certificate_authority(certificate_path, &certificate)?;
    check_certificate_signing_usage(certificate_path, &certificate)?;
    let validity = check_current_validity(certificate_path, &certificate)?;
    check_key_matches(certificate_path, &certificate, key_path, &key)?;
    check_self_signature(certificate_path, &certificate)?;
    Ok(Authority {
        certificate_path: certificate_path.to_owned(),
        validity,
        certificate_der,
        key,
    })
}

/// Reject even read-only group or other access to the private key.
fn check_key_permissions(path: &Path, mode: Mode) -> Result<(), CaError> {
    if mode.intersects(Mode::RWXG | Mode::RWXO) {
        return Err(CaError::ExposedKey {
            path: path.to_owned(),
            mode,
        });
    }
    Ok(())
}

/// Read exactly one PEM block with the expected label for this file.
fn read_pem_block(path: &Path, bytes: &[u8], label: PemLabel) -> Result<Vec<u8>, CaError> {
    let invalid_pem = |source| CaError::InvalidPem {
        path: path.to_owned(),
        label,
        source,
    };
    let blocks = pem::parse_many(bytes).map_err(|source| invalid_pem(Some(source)))?;
    let [block] = <[pem::Pem; 1]>::try_from(blocks).map_err(|_| invalid_pem(None))?;
    if block.tag() != label.as_str() {
        return Err(invalid_pem(None));
    }
    Ok(block.into_contents())
}

/// Read the private key from PKCS#8 DER, keeping it in memory that is cleared on drop.
fn parse_private_key(path: &Path, der: &[u8]) -> Result<Zeroizing<KeyPair>, CaError> {
    KeyPair::try_from(der)
        .map(Zeroizing::new)
        .map_err(|source| CaError::InvalidPrivateKey {
            path: path.to_owned(),
            source,
        })
}

/// Parse one DER certificate and reject any bytes the parser leaves behind.
fn parse_complete_certificate<'a>(
    path: &Path,
    der: &'a [u8],
) -> Result<X509Certificate<'a>, CaError> {
    let (rest, certificate) =
        parse_x509_certificate(der).map_err(|source| CaError::InvalidCertificate {
            path: path.to_owned(),
            source: source.into(),
        })?;
    if !rest.is_empty() {
        return Err(CaError::TrailingCertificateData {
            path: path.to_owned(),
        });
    }
    Ok(certificate)
}

/// Require the certificate to name itself as issuer before checking the signature.
fn check_self_issued(path: &Path, certificate: &X509Certificate<'_>) -> Result<(), CaError> {
    if certificate.issuer() != certificate.subject() {
        return Err(CaError::NotSelfIssued {
            path: path.to_owned(),
        });
    }
    Ok(())
}

/// Require the certificate's basic constraints to mark it as a CA.
fn check_certificate_authority(
    path: &Path,
    certificate: &X509Certificate<'_>,
) -> Result<(), CaError> {
    let constraints =
        certificate
            .basic_constraints()
            .map_err(|source| CaError::InvalidBasicConstraints {
                path: path.to_owned(),
                source,
            })?;
    if !constraints.is_some_and(|constraints| constraints.value.ca) {
        return Err(CaError::NotCertificateAuthority {
            path: path.to_owned(),
        });
    }
    Ok(())
}

/// A present key usage extension must permit signing certificates.
fn check_certificate_signing_usage(
    path: &Path,
    certificate: &X509Certificate<'_>,
) -> Result<(), CaError> {
    let usage = certificate
        .key_usage()
        .map_err(|source| CaError::InvalidKeyUsage {
            path: path.to_owned(),
            source,
        })?;
    if usage.is_some_and(|usage| !usage.value.key_cert_sign()) {
        return Err(CaError::MissingKeyCertSign {
            path: path.to_owned(),
        });
    }
    Ok(())
}

/// Require the current time to be strictly inside the certificate's dates.
fn check_current_validity(
    path: &Path,
    certificate: &X509Certificate<'_>,
) -> Result<Validity, CaError> {
    let dates = certificate.validity();
    let validity = Validity {
        start: dates.not_before.to_datetime(),
        end: dates.not_after.to_datetime(),
    };
    if !validity.contains(OffsetDateTime::now_utc()) {
        return Err(CaError::CertificateOutsideValidity {
            path: path.to_owned(),
        });
    }
    Ok(validity)
}

/// Check that the private key corresponds to the certificate's public key.
fn check_key_matches(
    certificate_path: &Path,
    certificate: &X509Certificate<'_>,
    key_path: &Path,
    key: &KeyPair,
) -> Result<(), CaError> {
    if certificate.public_key().subject_public_key.data != key.public_key_raw() {
        return Err(CaError::KeyMismatch {
            key_path: key_path.to_owned(),
            certificate_path: certificate_path.to_owned(),
        });
    }
    Ok(())
}

/// Verify the certificate's signature with its own public key, not just its issuer name.
fn check_self_signature(path: &Path, certificate: &X509Certificate<'_>) -> Result<(), CaError> {
    certificate
        .verify_signature(Some(certificate.public_key()))
        .map_err(|source| CaError::InvalidSignature {
            path: path.to_owned(),
            source,
        })
}

#[cfg(test)]
mod tests {
    use crate::fs::{FsError, WalkPolicy};
    use std::fs;

    use super::*;

    #[test]
    fn failed_certificate_write_removes_the_new_key_and_keeps_the_existing_certificate() {
        let Some(root) = crate::private_root::trusted_root() else {
            return;
        };
        let directory =
            PrivateDirectory::open(root.path(), &["instance"], WalkPolicy::PRIVATE).unwrap();
        let certificate_path = directory.path().join(CA_CERTIFICATE);
        let key_path = directory.path().join(CA_KEY);
        fs::write(&certificate_path, b"existing certificate").expect("write certificate");

        assert!(matches!(
            create(&directory),
            Err(CaError::Fs(FsError::DescriptorIo { path, source }))
                if path == certificate_path && source.kind() == std::io::ErrorKind::AlreadyExists
        ));
        assert!(!key_path.exists(), "a failed create left its key behind");
        assert_eq!(
            fs::read(&certificate_path).expect("read existing certificate"),
            b"existing certificate"
        );
    }
}
