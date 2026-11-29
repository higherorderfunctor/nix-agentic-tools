// cspell:words getuid rustix unwritable
mod common;
#[path = "common/private_root.rs"]
mod private_root;

use std::{
    fs::{self, File},
    os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    process::{Output, Stdio},
    thread,
    time::Duration as StdDuration,
};

use airlock::ca::{self, CaError, Instance, PemLabel, RuntimeBase};
use airlock::fs::{DirectoryProblem, FsError};
use common::{
    process::{command, in_runtime},
    replaceable_ancestor,
};
use private_root::trusted_root;
use rcgen::{
    BasicConstraints, CertificateParams, CustomExtension, DistinguishedName, DnType,
    ExtendedKeyUsagePurpose, IsCa, Issuer, KeyPair, KeyUsagePurpose,
};
use rustix::fs::Mode;
use tempfile::TempDir;
use time::{Duration, OffsetDateTime};
use x509_parser::pem::parse_x509_pem;

/// The default instance's CA under `XDG_RUNTIME_DIR` set to a private root.
struct Material {
    base: RuntimeBase,
    directory: PathBuf,
    certificate: PathBuf,
    key: PathBuf,
}

impl Material {
    fn new(root: &TempDir) -> Self {
        let directory = root.path().join("airlock/default");
        let certificate = directory.join("ca.pem");
        let key = directory.join("ca.key");
        Self {
            base: RuntimeBase::Xdg(root.path().to_owned()),
            directory,
            certificate,
            key,
        }
    }

    fn init(&self) -> Result<PathBuf, CaError> {
        ca::init(&self.base, &Instance::default())
    }

    /// Creates the instance directory as `init` would, with nothing in it.
    fn create_directory(&self) {
        fs::DirBuilder::new()
            .mode(0o700)
            .recursive(true)
            .create(&self.directory)
            .expect("create CA directory");
    }
}

fn mode(path: &Path) -> u32 {
    fs::metadata(path)
        .expect("read metadata")
        .permissions()
        .mode()
        & 0o777
}

fn set_mode(path: &Path, mode: u32) {
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).expect("set mode");
}

fn write_pair(material: &Material, certificate: &str, key: &str) {
    material.create_directory();
    fs::write(&material.certificate, certificate).expect("write certificate");
    set_mode(&material.certificate, 0o644);
    fs::write(&material.key, key).expect("write key");
    set_mode(&material.key, 0o600);
}

fn generated(
    is_ca: bool,
    not_before: OffsetDateTime,
    not_after: OffsetDateTime,
) -> (String, String) {
    let key = KeyPair::generate().expect("generate key");
    let mut parameters = CertificateParams::default();
    parameters.distinguished_name = DistinguishedName::new();
    parameters
        .distinguished_name
        .push(DnType::CommonName, "test certificate");
    parameters.not_before = not_before;
    parameters.not_after = not_after;
    if is_ca {
        parameters.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
        parameters.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign];
    } else {
        parameters.is_ca = IsCa::ExplicitNoCa;
        parameters.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
    }

    let certificate = parameters.self_signed(&key).expect("sign test certificate");
    (certificate.pem(), key.serialize_pem())
}

/// A currently valid CA pair signed by its own key, named as issued by
/// `issuer` and carrying `key_usages`, so only those can make init refuse it.
fn ca_with(
    issuer: &str,
    key_usages: Vec<KeyUsagePurpose>,
    extra_extension: Option<CustomExtension>,
) -> (String, String) {
    let key = KeyPair::generate().expect("generate key");
    let now = OffsetDateTime::now_utc();
    let mut parameters = CertificateParams::default();
    parameters.distinguished_name = DistinguishedName::new();
    parameters
        .distinguished_name
        .push(DnType::CommonName, "test certificate");
    parameters.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
    parameters.key_usages = key_usages;
    parameters.custom_extensions.extend(extra_extension);
    parameters.not_before = now - Duration::hours(1);
    parameters.not_after = now + Duration::days(365);
    let mut issuer_parameters = parameters.clone();
    issuer_parameters.distinguished_name = DistinguishedName::new();
    issuer_parameters
        .distinguished_name
        .push(DnType::CommonName, issuer);
    let certificate = parameters
        .signed_by(&key, &Issuer::from_params(&issuer_parameters, &key))
        .expect("sign with the subject key");
    (certificate.pem(), key.serialize_pem())
}

fn wrongly_signed() -> (String, String) {
    let subject_key = KeyPair::generate().expect("generate subject key");
    let signer = KeyPair::generate().expect("generate wrong signer");
    let now = OffsetDateTime::now_utc();
    let mut parameters = CertificateParams::default();
    parameters.distinguished_name = DistinguishedName::new();
    parameters
        .distinguished_name
        .push(DnType::CommonName, "wrongly signed certificate");
    parameters.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
    parameters.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign];
    parameters.not_before = now - Duration::hours(1);
    parameters.not_after = now + Duration::days(365);
    let issuer = Issuer::new(parameters.clone(), signer);
    let certificate = parameters
        .signed_by(&subject_key, &issuer)
        .expect("sign with the wrong key");

    (certificate.pem(), subject_key.serialize_pem())
}

fn with_trailing_der(text: &str) -> String {
    let block = pem::parse(text).expect("parse generated PEM");
    let mut der = block.contents().to_vec();
    der.extend_from_slice(&[0, 0]);
    pem::encode(&pem::Pem::new(block.tag(), der))
}

fn entries(directory: &Path) -> usize {
    fs::read_dir(directory).expect("read CA directory").count()
}

#[test]
fn init_generates_a_valid_private_pair_and_does_not_rotate_it() {
    let Some(root) = trusted_root() else { return };
    let material = Material::new(&root);
    let returned = material.init().expect("create CA");
    assert_eq!(returned, material.certificate);

    let metadata = fs::symlink_metadata(&material.directory).expect("directory metadata");
    assert_eq!(mode(&material.directory), 0o700);
    assert_eq!(mode(&root.path().join("airlock")), 0o700);
    assert_eq!(
        metadata.uid(),
        rustix::process::getuid().as_raw(),
        "another user owns the CA directory"
    );
    assert_eq!(mode(&material.key), 0o600);
    assert_eq!(mode(&material.certificate), 0o644);
    assert!(
        fs::read_to_string(&material.key)
            .expect("read key")
            .starts_with("-----BEGIN PRIVATE KEY-----")
    );

    let certificate_bytes = fs::read(&material.certificate).expect("read certificate DER");
    let (rest, certificate_pem) =
        parse_x509_pem(&certificate_bytes).expect("parse generated certificate PEM");
    assert!(rest.is_empty());
    let certificate = certificate_pem
        .parse_x509()
        .expect("parse generated certificate DER");
    let constraints = certificate
        .tbs_certificate
        .basic_constraints()
        .expect("parse basic constraints")
        .expect("basic constraints are present");
    assert!(constraints.value.ca);
    assert!(
        certificate
            .tbs_certificate
            .key_usage()
            .expect("parse key usage")
            .expect("key usage is present")
            .value
            .key_cert_sign()
    );
    assert_eq!(
        certificate.tbs_certificate.issuer(),
        certificate.tbs_certificate.subject()
    );
    certificate
        .verify_signature(None)
        .expect("verify self-signature");

    let original_certificate = fs::read(&material.certificate).expect("read original certificate");
    let original_key = fs::read(&material.key).expect("read original key");
    let reused = material.init().expect("reuse CA");
    assert_eq!(reused, material.certificate);
    assert_eq!(
        fs::read(&material.certificate).expect("read reused certificate"),
        original_certificate,
        "init replaced the certificate"
    );
    assert_eq!(
        fs::read(&material.key).expect("read reused key"),
        original_key,
        "init replaced the key"
    );
    assert_eq!(entries(&material.directory), 2);
}

#[test]
fn ca_init_cli_reports_only_the_explicit_instances_certificate_path() {
    let Some(root) = trusted_root() else { return };
    let directory = root.path().join("airlock/work_2-b");
    let output = in_runtime(root.path())
        .args(["ca", "init", "--instance", "work_2-b"])
        .output()
        .expect("run Airlock CA init");

    assert!(output.status.success(), "{output:?}");
    assert_eq!(
        String::from_utf8_lossy(&output.stdout),
        format!("{}\n", directory.join("ca.pem").display()),
        "the named instance must not use the default path or print its key path"
    );
    assert!(output.stderr.is_empty(), "unexpected stderr: {output:?}");
    assert_eq!(mode(&directory.join("ca.key")), 0o600);
}

#[test]
fn ca_init_refuses_an_unset_or_empty_runtime_directory_without_a_fallback() {
    let Some(root) = trusted_root() else { return };
    for (regression, runtime) in [
        ("an absent runtime falls back to TMPDIR", None),
        ("an empty runtime is treated as a location", Some("")),
    ] {
        let mut init = command();
        init.args(["ca", "init"])
            .env_remove("AIRLOCK_HOME")
            .env("TMPDIR", root.path());
        match runtime {
            Some(value) => init.env("XDG_RUNTIME_DIR", value),
            None => init.env_remove("XDG_RUNTIME_DIR"),
        };
        let output = init.output().expect("run Airlock CA init");
        assert!(!output.status.success(), "{regression}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("XDG_RUNTIME_DIR is unset or empty"),
            "{regression}: {output:?}"
        );
        assert_eq!(
            entries(root.path()),
            0,
            "{regression}: init created files in TMPDIR"
        );
    }
}

// Resolved against each process's working directory, a relative value would
// give `ca init` and `serve` started in different directories different CAs.
#[test]
fn ca_init_refuses_a_relative_runtime_directory() {
    let Some(root) = trusted_root() else { return };
    let output = in_runtime(Path::new("relative"))
        .args(["ca", "init"])
        .current_dir(root.path())
        .output()
        .expect("run Airlock CA init");
    assert!(!output.status.success(), "{output:?}");
    assert!(
        String::from_utf8_lossy(&output.stderr)
            .contains("XDG_RUNTIME_DIR must be an absolute path: relative"),
        "{output:?}"
    );
    assert_eq!(entries(root.path()), 0, "init created a relative directory");
}

#[test]
fn ca_init_refuses_a_relative_airlock_home() {
    let Some(root) = trusted_root() else { return };
    let output = command()
        .args(["ca", "init"])
        .env("AIRLOCK_HOME", "relative")
        .current_dir(root.path())
        .output()
        .expect("run Airlock CA init");
    assert!(!output.status.success(), "{output:?}");
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("AIRLOCK_HOME must be an absolute path"),
        "{output:?}"
    );
    assert_eq!(entries(root.path()), 0, "init created a relative directory");
}

// The test holds the lock an init in progress would hold. Without the lock,
// both runs finish before it is released, or one finds the other's half-made
// pair.
#[test]
fn concurrent_inits_wait_for_the_lock_and_share_one_valid_pair() {
    let Some(root) = trusted_root() else { return };
    let material = Material::new(&root);
    material.create_directory();
    let held = File::open(&material.directory).expect("open CA directory");
    held.lock().expect("hold the CA directory lock");
    let mut runs: Vec<_> = (0..2)
        .map(|_| {
            in_runtime(root.path())
                .args(["ca", "init"])
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .expect("start Airlock CA init")
        })
        .collect();
    thread::sleep(StdDuration::from_millis(300));
    for run in &mut runs {
        assert!(
            run.try_wait().expect("check CA init").is_none(),
            "init finished while another held the lock"
        );
    }
    assert_eq!(entries(&material.directory), 0);

    drop(held);
    for run in runs {
        let output = run.wait_with_output().expect("wait for CA init");
        assert!(output.status.success(), "output: {output:?}");
        assert!(output.stderr.is_empty(), "unexpected stderr: {output:?}");
        assert_eq!(
            String::from_utf8_lossy(&output.stdout),
            format!("{}\n", material.certificate.display())
        );
    }
    let certificate = fs::read(&material.certificate).expect("read certificate");
    material.init().expect("the shared pair is valid");
    assert_eq!(
        fs::read(&material.certificate).expect("reread certificate"),
        certificate
    );
    assert_eq!(entries(&material.directory), 2);
}

#[test]
fn init_refuses_unusable_existing_material_without_replacing_it() {
    let now = OffsetDateTime::now_utc();
    let valid = generated(true, now - Duration::hours(1), now + Duration::days(365));
    let wrong_key = KeyPair::generate().expect("generate mismatch key");
    let invalid_signature = wrongly_signed();
    let non_ca = generated(false, now - Duration::hours(1), now + Duration::days(365));
    let expired = generated(true, now - Duration::hours(2), now - Duration::hours(1));
    let future = generated(true, now + Duration::hours(1), now + Duration::days(365));
    let without_key_cert_sign = ca_with("test certificate", vec![KeyUsagePurpose::CrlSign], None);
    let foreign_issuer = ca_with(
        "another issuer",
        vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign],
        None,
    );

    // The same fixture with its own name as issuer and keyCertSign is
    // accepted, so each refusal below comes from the field it varies.
    let Some(root) = trusted_root() else { return };
    let material = Material::new(&root);
    let control = ca_with(
        "test certificate",
        vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign],
        None,
    );
    write_pair(&material, &control.0, &control.1);
    material.init().expect("accept the control pair");

    type MaterialCase = (&'static str, String, String, fn(&CaError) -> bool);
    // Duplicate the generated extensions without breaking the certificate DER.
    let duplicate_basic_constraints = ca_with(
        "test certificate",
        vec![KeyUsagePurpose::KeyCertSign],
        Some(CustomExtension::from_oid_content(
            &[2, 5, 29, 19],
            vec![0x30, 0x00],
        )),
    );
    let duplicate_key_usage = ca_with(
        "test certificate",
        vec![KeyUsagePurpose::KeyCertSign],
        Some(CustomExtension::from_oid_content(
            &[2, 5, 29, 15],
            vec![0x03, 0x02, 0x02, 0x04],
        )),
    );
    let cases: [MaterialCase; 17] = [
        (
            "duplicate basic constraints are accepted",
            duplicate_basic_constraints.0,
            duplicate_basic_constraints.1,
            |error| matches!(error, CaError::InvalidBasicConstraints { .. }),
        ),
        (
            "duplicate key uses are accepted",
            duplicate_key_usage.0,
            duplicate_key_usage.1,
            |error| matches!(error, CaError::InvalidKeyUsage { .. }),
        ),
        (
            "a certificate PEM block need not contain valid DER",
            pem::encode(&pem::Pem::new("CERTIFICATE", vec![0])),
            valid.1.clone(),
            |error| matches!(error, CaError::InvalidCertificate { .. }),
        ),
        (
            "one of several certificate PEM blocks is silently chosen",
            valid.0.repeat(2),
            valid.1.clone(),
            |error| {
                matches!(
                    error,
                    CaError::InvalidPem {
                        label: PemLabel::Certificate,
                        ..
                    }
                )
            },
        ),
        (
            "a well-formed PEM block with a wrong label is accepted",
            valid.0.replace("CERTIFICATE", "PRIVATE KEY"),
            valid.1.clone(),
            |error| {
                matches!(
                    error,
                    CaError::InvalidPem {
                        label: PemLabel::Certificate,
                        ..
                    }
                )
            },
        ),
        (
            "a different key is paired with the certificate",
            valid.0.clone(),
            wrong_key.serialize_pem(),
            |error| matches!(error, CaError::KeyMismatch { .. }),
        ),
        (
            "a leaf certificate is accepted as a CA",
            non_ca.0,
            non_ca.1,
            |error| matches!(error, CaError::NotCertificateAuthority { .. }),
        ),
        (
            "an issuer name substitutes for signature verification",
            invalid_signature.0,
            invalid_signature.1,
            |error| matches!(error, CaError::InvalidSignature { .. }),
        ),
        (
            "the expiry date is ignored",
            expired.0,
            expired.1,
            |error| matches!(error, CaError::CertificateOutsideValidity { .. }),
        ),
        ("the start date is ignored", future.0, future.1, |error| {
            matches!(error, CaError::CertificateOutsideValidity { .. })
        }),
        (
            "a present key usage need not permit certificate signing",
            without_key_cert_sign.0,
            without_key_cert_sign.1,
            |error| matches!(error, CaError::MissingKeyCertSign { .. }),
        ),
        (
            "a valid signature substitutes for issuer identity",
            foreign_issuer.0,
            foreign_issuer.1,
            |error| matches!(error, CaError::NotSelfIssued { .. }),
        ),
        (
            "certificate PEM accepts mismatched labels",
            valid.0.replace("END CERTIFICATE", "END PRIVATE KEY"),
            valid.1.clone(),
            |error| {
                matches!(
                    error,
                    CaError::InvalidPem {
                        label: PemLabel::Certificate,
                        ..
                    }
                )
            },
        ),
        (
            "key PEM accepts mismatched labels",
            valid.0.clone(),
            valid.1.replace("END PRIVATE KEY", "END CERTIFICATE"),
            |error| {
                matches!(
                    error,
                    CaError::InvalidPem {
                        label: PemLabel::PrivateKey,
                        ..
                    }
                )
            },
        ),
        (
            "certificate DER accepts trailing bytes",
            with_trailing_der(&valid.0),
            valid.1.clone(),
            |error| matches!(error, CaError::TrailingCertificateData { .. }),
        ),
        (
            "key DER accepts trailing bytes",
            valid.0.clone(),
            with_trailing_der(&valid.1),
            |error| matches!(error, CaError::InvalidPrivateKey { .. }),
        ),
        (
            "zero certificate PEM blocks are not refused",
            "not a certificate".to_owned(),
            valid.1,
            |error| {
                matches!(
                    error,
                    CaError::InvalidPem {
                        label: PemLabel::Certificate,
                        ..
                    }
                )
            },
        ),
    ];

    for (regression, certificate, key, expected_error) in cases {
        let Some(root) = trusted_root() else { return };
        let material = Material::new(&root);
        write_pair(&material, &certificate, &key);
        let original_certificate = fs::read(&material.certificate).expect("read certificate");
        let original_key = fs::read(&material.key).expect("read key");
        let error = material
            .init()
            .expect_err("unusable CA material must be refused");
        assert!(expected_error(&error), "{regression}: {error:?}");
        assert_eq!(
            fs::read(&material.certificate).expect("reread certificate"),
            original_certificate,
            "{regression}: certificate was replaced"
        );
        assert_eq!(
            fs::read(&material.key).expect("reread key"),
            original_key,
            "{regression}: key was replaced"
        );
        assert_eq!(entries(&material.directory), 2, "{regression}");
    }
}

#[test]
fn init_recovers_lone_key_and_refuses_lone_certificate_and_exposed_material() {
    let Some(root) = trusted_root() else { return };
    let material = Material::new(&root);
    material.init().expect("create CA");
    let key = fs::read(&material.key).expect("read key");

    fs::remove_file(&material.certificate).expect("remove certificate");
    material.init().expect("lone key must be replaced");
    assert_ne!(
        fs::read(&material.key).expect("reread key"),
        key,
        "lone key was kept"
    );
    material.init().expect("replacement pair must validate");
    assert_eq!(entries(&material.directory), 2);

    let certificate = fs::read(&material.certificate).expect("read certificate");
    let key = fs::read(&material.key).expect("read key");
    fs::remove_file(&material.key).expect("remove key");
    let error = material
        .init()
        .expect_err("certificate-only material must be refused");
    assert!(matches!(
        error,
        CaError::MissingKey { certificate_path, key_path }
            if certificate_path == material.certificate && key_path == material.key
    ));
    assert_eq!(
        fs::read(&material.certificate).expect("reread certificate"),
        certificate,
        "refusal replaced the existing certificate"
    );

    fs::write(&material.key, &key).expect("restore key");
    for (regression, exposed) in [
        ("the key can be read by its group", 0o640),
        ("the key can be read by others", 0o604),
        ("the key can be executed by its group", 0o610),
    ] {
        set_mode(&material.key, exposed);
        let error = material.init().expect_err("exposed key must be refused");
        assert!(
            matches!(
                error,
                CaError::ExposedKey { ref path, mode }
                    if path == &material.key && mode == Mode::from_raw_mode(exposed as _)
            ),
            "{regression} ({exposed:o}): {error:?}"
        );
    }
    set_mode(&material.key, 0o600);

    for (regression, exposed) in [
        ("the CA directory allows group access", 0o750),
        ("the CA directory allows others to traverse it", 0o701),
    ] {
        set_mode(&material.directory, exposed);
        let error = material
            .init()
            .expect_err("exposed directory must be refused");
        assert!(
            matches!(
                error,
                CaError::Fs(FsError::UnsafeDirectory { ref path, problem: DirectoryProblem::ForbiddenPermissions })
                    if path == &material.directory
            ),
            "{regression} ({exposed:o}): {error:?}"
        );
    }
    set_mode(&material.directory, 0o700);
}

#[test]
fn init_accepts_modes_stricter_than_0700_and_0600() {
    let Some(root) = trusted_root() else { return };
    let material = Material::new(&root);
    material.init().expect("create CA");
    set_mode(&material.key, 0o400);
    set_mode(&material.directory, 0o500);
    let reused = material.init();
    set_mode(&material.directory, 0o700);
    assert_eq!(reused.expect("reuse stricter modes"), material.certificate);
}

/// `ca init` with `AIRLOCK_HOME` set to `home` and an `XDG_RUNTIME_DIR` it
/// must not use.
fn init_in_home(root: &TempDir, home: &Path) -> Output {
    let runtime = root.path().join("xdg");
    fs::create_dir_all(&runtime).expect("create unused runtime directory");
    let output = command()
        .args(["ca", "init"])
        .env("AIRLOCK_HOME", home)
        .env("XDG_RUNTIME_DIR", &runtime)
        .output()
        .expect("run Airlock CA init");
    assert_eq!(
        entries(&runtime),
        0,
        "AIRLOCK_HOME did not replace XDG_RUNTIME_DIR"
    );
    output
}

/// Creates `home` (and any parents) as a private directory, as an operator
/// must before pointing `AIRLOCK_HOME` at it.
fn create_home(home: &Path) {
    fs::DirBuilder::new()
        .mode(0o700)
        .recursive(true)
        .create(home)
        .expect("create AIRLOCK_HOME");
}

/// The directory a refusal names as unable to hold `directory`.
fn refused_ancestor(output: &Output, directory: &Path) -> Option<PathBuf> {
    let stderr = String::from_utf8_lossy(&output.stderr);
    let refused = stderr
        .strip_prefix("airlock: ")?
        .strip_suffix('\n')?
        .split_once(&format!(" cannot hold {}: it ", directory.display()))?
        .0;
    Some(PathBuf::from(refused))
}

/// Init under `home` succeeds in its canonical runtime directory when nothing
/// above `root` is replaceable, and otherwise refuses exactly the nearest
/// replaceable directory: a build sandbox or a shared /tmp can hold the root.
fn assert_home_accepted(root: &TempDir, home: &Path, canonical_home: &Path) {
    let directory = canonical_home.join("runtime/default");
    let output = init_in_home(root, home);
    match replaceable_ancestor(root.path()) {
        None => {
            assert!(output.status.success(), "{output:?}");
            assert_eq!(
                String::from_utf8_lossy(&output.stdout),
                format!("{}\n", directory.join("ca.pem").display()),
                "init must use the canonical path"
            );
            assert_eq!(mode(&directory), 0o700);
            assert_eq!(mode(&directory.join("ca.key")), 0o600);
        }
        Some(replaceable) => assert_eq!(
            refused_ancestor(&output, &directory),
            Some(replaceable),
            "{output:?}"
        ),
    }
}

/// `root/shared/private`, a private directory inside a shared one.
fn shared_with_private(root: &TempDir) -> (PathBuf, PathBuf) {
    let shared = root.path().join("shared");
    let private = shared.join("private");
    fs::DirBuilder::new()
        .mode(0o700)
        .recursive(true)
        .create(&private)
        .expect("create private directory in a shared one");
    (shared, private)
}

// The private directory between the shared one and AIRLOCK_HOME passes, so a
// check of only the nearest existing directory accepts this path.
#[test]
fn airlock_home_refuses_an_ancestor_others_can_write() {
    let Some(root) = trusted_root() else { return };
    let (shared, private) = shared_with_private(&root);
    let home = private.join("home");
    create_home(&home);
    let canonical_shared = fs::canonicalize(&shared).expect("canonical shared directory");
    let canonical_home = fs::canonicalize(&private)
        .expect("canonical private directory")
        .join("home");
    for (regression, writable) in [
        ("an other-writable ancestor is unchecked", 0o707),
        ("a sticky ancestor is exempt from the write check", 0o1777),
    ] {
        set_mode(&shared, writable);
        let output = init_in_home(&root, &home);
        assert!(
            !output.status.success(),
            "{regression} ({writable:o}): {output:?}"
        );
        assert_eq!(
            refused_ancestor(&output, &canonical_home.join("runtime/default")),
            Some(canonical_shared.clone()),
            "{regression} ({writable:o}): {output:?}"
        );
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("is writable by group or others"),
            "{regression} ({writable:o}): {output:?}"
        );
        assert_eq!(
            entries(&home),
            0,
            "{regression} ({writable:o}): refused after creating files"
        );
    }
    set_mode(&shared, 0o700);
    assert_home_accepted(&root, &home, &canonical_home);
}

// A `runtime/` that already exists inside the home with loose modes is
// refused too: another user who can write it could swap the instance
// directory after init checks it.
#[test]
fn airlock_home_refuses_a_runtime_directory_others_can_write() {
    let Some(root) = trusted_root() else { return };
    let home = root.path().join("home");
    create_home(&home);
    let runtime = home.join("runtime");
    fs::create_dir(&runtime).expect("create runtime directory");
    set_mode(&runtime, 0o777);
    let canonical_runtime = fs::canonicalize(&runtime).expect("canonical runtime directory");
    let expected = replaceable_ancestor(&home).unwrap_or(canonical_runtime.clone());

    let output = init_in_home(&root, &home);

    assert!(!output.status.success(), "{output:?}");
    assert_eq!(
        refused_ancestor(&output, &canonical_runtime.join("default")),
        Some(expected),
        "{output:?}"
    );
    assert!(!runtime.join("default").join("ca.key").exists());
}

// The link sits in the private root, and the directory it names is private
// too: only the shared directory above that target makes the path
// replaceable, so a check of the path as written accepts it.
#[test]
fn airlock_home_refuses_a_symlinked_ancestor_that_resolves_into_a_shared_directory() {
    let Some(root) = trusted_root() else { return };
    let (shared, private) = shared_with_private(&root);
    set_mode(&shared, 0o770);
    let link = root.path().join("link");
    std::os::unix::fs::symlink(&private, &link).expect("link the private directory");
    let canonical_shared = fs::canonicalize(&shared).expect("canonical shared directory");

    let home = private.join("home");
    create_home(&home);
    let output = init_in_home(&root, &link.join("home"));
    assert!(!output.status.success(), "{output:?}");
    assert_eq!(
        refused_ancestor(
            &output,
            &canonical_shared.join("private/home/runtime/default")
        ),
        Some(canonical_shared),
        "{output:?}"
    );
    assert_eq!(entries(&home), 0, "init wrote through the link");
}

// Through a link to a private directory, the path as written and its canonical
// form name the same files, so only the printed path tells a resolver that
// keeps the written path apart from one that uses the canonical path.
#[test]
fn airlock_home_creates_and_reports_its_canonical_runtime_directory() {
    let Some(root) = trusted_root() else { return };
    let private = root.path().join("private");
    fs::DirBuilder::new()
        .mode(0o700)
        .create(&private)
        .expect("create private directory");
    let link = root.path().join("link");
    std::os::unix::fs::symlink(&private, &link).expect("link the private directory");
    let canonical_home = fs::canonicalize(&private)
        .expect("canonical private directory")
        .join("home");
    create_home(&canonical_home);
    assert_home_accepted(&root, &link.join("home"), &canonical_home);
}

#[test]
fn a_missing_airlock_home_is_refused_and_nothing_is_created() {
    let Some(root) = trusted_root() else { return };
    let home = root.path().join("missing/home");
    let output = init_in_home(&root, &home);
    assert!(!output.status.success(), "{output:?}");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains(&format!("{} does not exist: create it", home.display())),
        "{output:?}"
    );
    assert!(!root.path().join("missing").exists());
}

#[test]
fn an_empty_airlock_home_does_not_override_xdg_runtime_dir() {
    let Some(root) = trusted_root() else { return };
    let material = Material::new(&root);
    let output = in_runtime(root.path())
        .args(["ca", "init"])
        .env("AIRLOCK_HOME", "")
        .output()
        .expect("run Airlock CA init");
    assert!(output.status.success(), "{output:?}");
    assert_eq!(
        String::from_utf8_lossy(&output.stdout),
        format!("{}\n", material.certificate.display())
    );
}

// A directory that cannot take a new file makes the first write fail: the
// error names the key file and nothing appears under the final names.
#[test]
fn init_in_a_directory_that_takes_no_files_names_the_key_and_leaves_nothing() {
    let Some(root) = trusted_root() else { return };
    let material = Material::new(&root);
    material.create_directory();
    set_mode(&material.directory, 0o500);
    let result = material.init();
    set_mode(&material.directory, 0o700);
    let error = result.expect_err("an unwritable directory must be refused");
    assert!(
        matches!(
            error,
            CaError::Fs(FsError::DescriptorIo { ref path, ref source })
                if path == &material.key && source.kind() == std::io::ErrorKind::PermissionDenied
        ),
        "{error:?}"
    );
    assert_eq!(entries(&material.directory), 0);
}
