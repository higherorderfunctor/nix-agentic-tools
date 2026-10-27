// cspell:words rcgen rustix thiserror
//! Errors shared by CA setup, storage and validation. The CLI uses the short
//! messages; callers can match the refusal and inspect its source.

use std::{
    io,
    path::{Path, PathBuf},
};

use rustix::fs::Mode;
use thiserror::Error;
use x509_parser::error::X509Error;

/// Why CA setup could not select a location, use a file, or accept a pair.
#[derive(Debug, Error)]
pub enum CaError {
    // Location and storage
    #[error("an instance name is one or more ASCII letters, digits, `_` or `-`")]
    InvalidInstanceName,
    #[error("{path}")]
    Io {
        path: PathBuf,
        #[source]
        source: io::Error,
    },
    #[error("{path} does not exist: create it, or point AIRLOCK_HOME elsewhere")]
    MissingAirlockHome {
        path: PathBuf,
        #[source]
        source: io::Error,
    },
    #[error("{certificate_path} exists without {key_path}; remove it before creating a new CA")]
    MissingKey {
        certificate_path: PathBuf,
        key_path: PathBuf,
    },
    #[error(
        "XDG_RUNTIME_DIR is unset or empty; set it, or AIRLOCK_HOME, to choose where Airlock keeps its runtime files"
    )]
    MissingRuntimeBase,
    #[error("AIRLOCK_HOME must be an absolute path: {path}")]
    RelativeAirlockHome { path: PathBuf },
    #[error("XDG_RUNTIME_DIR must be an absolute path: {path}")]
    RelativeRuntimeDirectory { path: PathBuf },
    #[error("{directory} cannot hold {path}: it {problem}")]
    UnsafeAncestor {
        directory: PathBuf,
        path: PathBuf,
        problem: AncestorProblem,
    },
    #[error("{path} cannot hold the CA: it {problem}")]
    UnsafeDirectory {
        path: PathBuf,
        problem: DirectoryProblem,
    },

    // CA material
    #[error("CA certificate {path} is not currently valid")]
    CertificateOutsideValidity { path: PathBuf },
    #[error("CA key {path} must grant no group or other permissions (now {mode:04o})", mode = .mode.as_raw_mode())]
    ExposedKey { path: PathBuf, mode: Mode },
    #[error("{path}: could not generate CA material")]
    GenerationFailed {
        path: PathBuf,
        #[source]
        source: rcgen::Error,
    },
    #[error("{path} is not usable: has invalid basic constraints")]
    InvalidBasicConstraints {
        path: PathBuf,
        #[source]
        source: X509Error,
    },
    #[error("{path} is not usable: expected a valid X.509 certificate")]
    InvalidCertificate {
        path: PathBuf,
        #[source]
        source: X509Error,
    },
    #[error("{path} is not usable: has an invalid key usage")]
    InvalidKeyUsage {
        path: PathBuf,
        #[source]
        source: X509Error,
    },
    #[error("{path} is not usable: expected one {} PEM block", label.as_str())]
    InvalidPem {
        path: PathBuf,
        label: PemLabel,
        #[source]
        source: Option<pem::PemError>,
    },
    #[error("{path} is not usable: expected a PKCS#8 private key")]
    InvalidPrivateKey {
        path: PathBuf,
        #[source]
        source: rcgen::Error,
    },
    #[error("{path} is not usable: has an invalid signature")]
    InvalidSignature {
        path: PathBuf,
        #[source]
        source: X509Error,
    },
    #[error("CA key {key_path} does not match certificate {certificate_path}")]
    KeyMismatch {
        key_path: PathBuf,
        certificate_path: PathBuf,
    },
    #[error("{path} is not usable: CA key usage must include keyCertSign")]
    MissingKeyCertSign { path: PathBuf },
    #[error("{path} is not a CA certificate")]
    NotCertificateAuthority { path: PathBuf },
    #[error("{path} is not usable: expected a self-signed certificate")]
    NotSelfIssued { path: PathBuf },
    #[error("{path} is not usable: expected one complete X.509 certificate")]
    TrailingCertificateData { path: PathBuf },
}

impl CaError {
    /// An I/O failure on `path`.
    pub(super) fn io(path: &Path, source: io::Error) -> Self {
        Self::Io {
            path: path.to_owned(),
            source,
        }
    }
}

/// Why the CA path cannot safely sit below an ancestor.
#[derive(Debug, Error)]
pub enum AncestorProblem {
    #[error("is owned by neither this user nor root")]
    OtherOwner,
    #[error("is writable by group or others")]
    SharedWrite,
}

/// Why the CA directory is not private to the current user.
#[derive(Debug, Error)]
pub enum DirectoryProblem {
    #[error("is not owned by this user")]
    OtherOwner,
    #[error("grants group or other permissions")]
    SharedAccess,
}

/// The expected label on the one PEM block in a CA file.
#[derive(Clone, Copy, Debug)]
pub enum PemLabel {
    Certificate,
    PrivateKey,
}

impl PemLabel {
    /// The label as written in the file and shown in a refusal.
    pub(super) fn as_str(self) -> &'static str {
        match self {
            Self::Certificate => "CERTIFICATE",
            Self::PrivateKey => "PRIVATE KEY",
        }
    }
}
