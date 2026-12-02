//! Exercise CA initialization and read-only checks through the library and CLI.
// cspell:words rustix
#[path = "common/private_root.rs"]
mod private_root;
#[path = "common/process.rs"]
mod process;

use std::{
    collections::BTreeMap,
    ffi::OsStr,
    fs::{self, File},
    os::unix::ffi::OsStrExt,
    os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt, symlink},
    path::{Path, PathBuf},
    process::{Output, Stdio},
    thread,
    time::Duration as StdDuration,
};

use airlock::{
    ca::{self, Authority, CaError, PemLabel, RuntimeBase},
    fs::{DirectoryProblem, FsError},
};
use private_root::trusted_root;
use process::{command, in_runtime};
use rcgen::{
    BasicConstraints, CertificateParams, CustomExtension, DistinguishedName, DnType,
    ExtendedKeyUsagePurpose, IsCa, Issuer, KeyPair, KeyUsagePurpose, PublicKeyData,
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
            base: RuntimeBase::xdg(root.path().to_owned()).unwrap(),
            directory,
            certificate,
            key,
        }
    }

    fn init(&self) -> Result<PathBuf, CaError> {
        ca::init(&self.base, &"default".parse()?)
    }

    fn pair(&self) -> (String, String) {
        (
            fs::read_to_string(&self.certificate).unwrap(),
            fs::read_to_string(&self.key).unwrap(),
        )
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
    fs::metadata(path).unwrap().permissions().mode() & 0o777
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

fn ca_parameters(name: &str) -> CertificateParams {
    let mut params = CertificateParams::default();
    params.distinguished_name = DistinguishedName::new();
    params.distinguished_name.push(DnType::CommonName, name);
    params.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
    params.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign];
    let now = OffsetDateTime::now_utc();
    params.not_before = now - Duration::hours(1);
    params.not_after = now + Duration::days(365);
    params
}

fn generated(
    is_ca: bool,
    not_before: OffsetDateTime,
    not_after: OffsetDateTime,
) -> (String, String) {
    let key = KeyPair::generate().expect("generate key");
    let mut parameters = ca_parameters("test certificate");
    parameters.not_before = not_before;
    parameters.not_after = not_after;
    if !is_ca {
        parameters.key_usages.clear();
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
    let mut parameters = ca_parameters("test certificate");
    parameters.key_usages = key_usages;
    parameters.custom_extensions.extend(extra_extension);
    let issuer_parameters = ca_parameters(issuer);
    let certificate = parameters
        .signed_by(&key, &Issuer::from_params(&issuer_parameters, &key))
        .expect("sign with the subject key");
    (certificate.pem(), key.serialize_pem())
}

fn wrongly_signed() -> (String, String) {
    let subject_key = KeyPair::generate().expect("generate subject key");
    let signer = KeyPair::generate().expect("generate wrong signer");
    let parameters = ca_parameters("wrongly signed certificate");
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

#[track_caller]
fn without_changing_pair<T>(directory: &Path, operation: impl FnOnce() -> T) -> T {
    let snapshot = || {
        fs::read_dir(directory)
            .unwrap()
            .map(|entry| {
                let entry = entry.unwrap();
                let path = entry.path();
                let metadata = path.symlink_metadata().unwrap();
                (
                    entry.file_name(),
                    (fs::read(path).unwrap(), metadata.mode(), metadata.ino()),
                )
            })
            .collect::<BTreeMap<_, _>>()
    };
    let before = snapshot();
    let result = operation();
    assert!(
        snapshot() == before,
        "check changed the CA directory entries or files"
    );
    result
}

#[test]
fn init_generates_a_valid_private_pair_and_does_not_rotate_it() {
    let Some(root) = trusted_root() else { return };
    let material = Material::new(&root);
    let returned = material.init().expect("create CA");
    assert_eq!(returned, material.certificate);

    assert_eq!(mode(&material.key), 0o600);
    assert_eq!(mode(&material.certificate), 0o644);
    let original = material.pair();
    assert!(original.1.starts_with("-----BEGIN PRIVATE KEY-----"));
    let (rest, certificate_pem) = parse_x509_pem(original.0.as_bytes()).unwrap();
    assert!(rest.is_empty());
    let certificate = certificate_pem.parse_x509().unwrap();
    let tbs = &certificate.tbs_certificate;
    assert!(tbs.basic_constraints().unwrap().unwrap().value.ca);
    assert!(tbs.key_usage().unwrap().unwrap().value.key_cert_sign());
    assert_eq!(tbs.issuer(), tbs.subject());
    certificate
        .verify_signature(None)
        .expect("verify self-signature");

    let reused = material.init().expect("reuse CA");
    assert_eq!(reused, material.certificate);
    assert_eq!(material.pair(), original, "init rotated the pair");
    assert_eq!(entries(&material.directory), 2);
}

// The key is published before the certificate, so when the directory takes no
// new files the error names the key and nothing appears under either name.
#[test]
fn init_in_a_directory_that_takes_no_files_names_the_key_and_leaves_nothing() {
    let Some(root) = trusted_root() else { return };
    if !private_root::permission_bits_apply(root.path()) {
        return;
    }
    let material = Material::new(&root);
    material.create_directory();
    set_mode(&material.directory, 0o500);
    let result = material.init();
    set_mode(&material.directory, 0o700);
    let error = result.expect_err("a directory that takes no new files must be refused");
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

fn assert_reports_certificate(output: &Output, path: &Path) {
    assert!(output.status.success(), "{output:?}");
    assert_eq!(output.stdout, [path.as_os_str().as_bytes(), b"\n"].concat());
    assert!(output.stderr.is_empty(), "{output:?}");
}

#[test]
fn ca_commands_report_only_the_explicit_instances_certificate_path() {
    let Some(root) = trusted_root() else { return };
    // A non-UTF-8 base checks the raw-bytes output; filesystems that refuse
    // such names (as macOS does) still check exact output with a plain name.
    let create = |name: &OsStr| {
        let path = root.path().join(name);
        fs::DirBuilder::new()
            .mode(0o700)
            .create(&path)
            .map(|()| path)
    };
    let runtime = create(OsStr::from_bytes(b"base-\xff"))
        .or_else(|_| create(OsStr::new("base")))
        .unwrap();
    let directory = runtime.join("airlock/work_2-b");
    let run = |action| {
        in_runtime(&runtime)
            .args(["ca", action, "--instance", "work_2-b"])
            .output()
            .unwrap()
    };
    let certificate = directory.join("ca.pem");
    assert_reports_certificate(&run("init"), &certificate);
    let output = without_changing_pair(&directory, || run("check"));
    assert_reports_certificate(&output, &certificate);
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

#[test]
fn relative_bases_do_not_select_a_ca_in_the_working_directory() {
    let Some(root) = trusted_root() else { return };
    for variable in ["AIRLOCK_HOME", "XDG_RUNTIME_DIR"] {
        let output = in_runtime(root.path())
            .env(variable, "relative")
            .args(["ca", "init"])
            .current_dir(root.path())
            .output()
            .unwrap();
        assert!(!output.status.success(), "{output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr)
                .contains(&format!("{variable} must be an absolute path")),
            "{output:?}"
        );
        assert_eq!(entries(root.path()), 0);
    }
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

    fn invalid_certificate_pem(error: &CaError) -> bool {
        matches!(
            error,
            CaError::InvalidPem {
                label: PemLabel::Certificate,
                ..
            }
        )
    }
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
            invalid_certificate_pem,
        ),
        (
            "a well-formed PEM block with a wrong label is accepted",
            valid.0.replace("CERTIFICATE", "PRIVATE KEY"),
            valid.1.clone(),
            invalid_certificate_pem,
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
            invalid_certificate_pem,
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
            invalid_certificate_pem,
        ),
    ];

    for (regression, certificate, key, expected_error) in cases {
        let Some(root) = trusted_root() else { return };
        let material = Material::new(&root);
        write_pair(&material, &certificate, &key);
        let error = material
            .init()
            .expect_err("unusable CA material must be refused");
        assert!(expected_error(&error), "{regression}: {error:?}");
        assert_eq!(material.pair(), (certificate, key), "{regression}");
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
    set_mode(&material.key, 0o400);
    assert_eq!(
        material.init().expect("reuse a read-only key"),
        material.certificate
    );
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

#[test]
fn airlock_home_creates_and_reports_its_canonical_runtime_directory() {
    let Some(root) = trusted_root() else { return };
    let link = root.path().join("home-alias");
    symlink(root.path(), &link).unwrap();
    let output = init_in_home(&root, &link);
    let certificate = root.path().join("runtime/default/ca.pem");
    assert_reports_certificate(&output, &certificate);
    assert!(certificate.is_file());
}

#[test]
fn managed_home_provisions_only_private_children_of_the_existing_parent() {
    let Some(root) = trusted_root() else { return };
    let child = root.path().join("airlock");
    let home = child.join("main");
    let init = || {
        command()
            .args(["ca", "init", "--instance", "main", "--create-home-under"])
            .arg(root.path())
            .env("AIRLOCK_HOME", &home)
            .output()
            .unwrap()
    };
    let destination = root.path().join("elsewhere");
    assert_private_symlink_refused(&destination, &child, init);
    fs::remove_file(&child).unwrap();
    assert_reports_certificate(&init(), &home.join("runtime/main/ca.pem"));
}

/// A private target would pass the mode check if the command followed the link.
fn assert_private_symlink_refused(destination: &Path, link: &Path, run: impl FnOnce() -> Output) {
    fs::DirBuilder::new()
        .mode(0o700)
        .create(destination)
        .unwrap();
    symlink(destination, link).unwrap();
    let output = run();
    assert!(!output.status.success(), "{output:?}");
    assert_eq!(
        output.stderr,
        format!("airlock: directory {} is a symbolic link\n", link.display()).as_bytes()
    );
    assert_eq!(entries(destination), 0);
}

/// Both routes must reject a link below the base without writing into its destination.
fn assert_owned_link_refused(variable: &str, relative: &str) {
    let Some(root) = trusted_root() else { return };
    let run = || {
        in_runtime(root.path())
            .env(variable, root.path())
            .args(["ca", "init"])
            .output()
            .unwrap()
    };
    let control = run();
    assert!(control.status.success(), "{control:?}");
    let link = root.path().join(relative);
    fs::remove_dir_all(&link).unwrap();
    let destination = root.path().join("destination");
    assert_private_symlink_refused(&destination, &link, run);
}

#[test]
fn xdg_refuses_a_link_in_place_of_airlock() {
    assert_owned_link_refused("XDG_RUNTIME_DIR", "airlock");
}

#[test]
fn airlock_home_refuses_a_link_in_place_of_the_instance() {
    assert_owned_link_refused("AIRLOCK_HOME", "runtime/default");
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
    assert_reports_certificate(&output, &material.certificate);
}

#[test]
fn check_refuses_missing_or_partial_material_without_repair() {
    let Some(root) = trusted_root() else { return };
    let material = Material::new(&root);
    let instance = "default".parse().unwrap();
    let check = || Authority::open(&material.base, &instance);
    let output = in_runtime(root.path())
        .args(["ca", "check"])
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(output.stdout.is_empty());
    let parent = material.directory.parent().unwrap();
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains(&format!(
            "directory {} is missing and may not be created",
            parent.display()
        )),
        "{stderr}"
    );
    for missing in [parent, &material.directory] {
        assert!(
            matches!(check(), Err(CaError::Fs(FsError::UnsafeDirectory { path, problem: DirectoryProblem::Missing })) if path == missing)
        );
        assert_eq!(entries(missing.parent().unwrap()), 0);
        fs::DirBuilder::new().mode(0o700).create(missing).unwrap();
    }
    assert!(
        matches!(check(), Err(CaError::MissingCertificate {path}) if path == material.certificate)
    );
    assert_eq!(material.directory.read_dir().unwrap().count(), 0);
    for lone in [&material.key, &material.certificate] {
        fs::write(lone, b"original bytes").unwrap();
        let result = check();
        if lone == &material.key {
            assert!(
                matches!(result, Err(CaError::MissingCertificate {path}) if path == material.certificate)
            );
        } else {
            assert!(
                matches!(result, Err(CaError::MissingKey {key_path, ..}) if key_path == material.key)
            );
        }
        assert_eq!(material.directory.read_dir().unwrap().count(), 1);
        assert_eq!(fs::read(lone).unwrap(), b"original bytes");
        fs::remove_file(lone).unwrap();
    }
}

#[test]
fn check_retains_the_validated_pair_and_refuses_exposed_or_invalid_material() {
    let Some(root) = trusted_root() else { return };
    let material = Material::new(&root);
    let path = material.init().unwrap();
    let instance = "default".parse().unwrap();
    let check = || Authority::open(&material.base, &instance);
    let authority = without_changing_pair(&material.directory, check).unwrap();
    let (certificate, key) = material.pair();
    assert_eq!(authority.certificate_path(), path);
    assert_eq!(
        authority.certificate_der(),
        pem::parse(&certificate).unwrap().contents()
    );
    let (_, parsed) = x509_parser::parse_x509_certificate(authority.certificate_der()).unwrap();
    assert_eq!(
        authority.signing_key().subject_public_key_info(),
        parsed.public_key().raw
    );

    set_mode(&material.key, 0o640);
    assert!(matches!(check(), Err(CaError::ExposedKey {path, ..}) if path == material.key));
    assert_eq!(material.directory.read_dir().unwrap().count(), 2);
    assert_eq!(mode(&material.key), 0o640);
    assert_eq!(material.pair(), (certificate, key));

    set_mode(&material.key, 0o600);
    fs::write(&path, b"invalid").unwrap();
    let result = without_changing_pair(&material.directory, check);
    assert!(matches!(result, Err(CaError::InvalidPem {path: refused, ..}) if refused == path));
}
