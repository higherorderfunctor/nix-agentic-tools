// cspell:words geteuid RGRP rustix RWXU WGRP WOTH XGRP XOTH
//! Give `ca::init` a private, locked CA directory. These checks guard against
//! other users; the sandbox guards against other processes of the same user.

use std::{
    fs::{self, DirBuilder, File},
    io,
    os::unix::fs::{DirBuilderExt as _, MetadataExt as _},
    path::{Path, PathBuf},
};

use rustix::{
    fs::Mode,
    process::{Uid, geteuid},
};

use super::{
    CaError, NON_OWNER_PERMISSIONS,
    error::{AncestorProblem, DirectoryProblem},
    location::{Instance, RuntimeBase},
    permission_mode,
};

/// Create or open `instance`'s CA directory under `base`. Init holds the
/// returned file open to keep its canonical directory locked.
pub(super) fn create_and_lock(
    base: &RuntimeBase,
    instance: &Instance,
) -> Result<(PathBuf, File), CaError> {
    let user = geteuid();
    let requested = match base {
        RuntimeBase::Home(home) => {
            let home = fs::canonicalize(home).map_err(|source| {
                if source.kind() == io::ErrorKind::NotFound {
                    CaError::MissingAirlockHome {
                        path: home.clone(),
                        source,
                    }
                } else {
                    CaError::io(home, source)
                }
            })?;
            let requested = RuntimeBase::Home(home.clone()).instance_directory(instance);
            // Check AIRLOCK_HOME before creating anything; unlike XDG_RUNTIME_DIR,
            // it is not necessarily under the user's control.
            for ancestor in home.ancestors() {
                check_ancestor(ancestor, &requested, user)?;
            }
            requested
        }
        RuntimeBase::Xdg(_) => base.instance_directory(instance),
    };
    DirBuilder::new()
        .recursive(true)
        .mode(Mode::RWXU.as_raw_mode() as _)
        .create(&requested)
        .map_err(|source| CaError::io(&requested, source))?;
    let path = fs::canonicalize(&requested).map_err(|source| CaError::io(&requested, source))?;
    // An existing runtime directory could let another user swap the CA
    // directory even when AIRLOCK_HOME itself is safe.
    if let (RuntimeBase::Home(_), Some(runtime)) = (base, path.parent()) {
        check_ancestor(runtime, &path, user)?;
    }

    let (owner, mode) = read_access(&path)?;
    check_directory_access(&path, owner, mode, user)?;

    let directory = File::open(&path).map_err(|source| CaError::io(&path, source))?;
    directory
        .lock()
        .map_err(|source| CaError::io(&path, source))?;
    Ok((path, directory))
}

/// Read each ancestor's access before it is used to hold the CA directory.
fn check_ancestor(directory: &Path, requested: &Path, user: Uid) -> Result<(), CaError> {
    let (owner, mode) = read_access(directory)?;
    check_ancestor_access(directory, requested, owner, mode, user)
}

/// Turn a directory's metadata into the owner and permissions used by both checks.
fn read_access(path: &Path) -> Result<(Uid, Mode), CaError> {
    let metadata = fs::metadata(path).map_err(|source| CaError::io(path, source))?;
    Ok((Uid::from_raw(metadata.uid()), permission_mode(&metadata)))
}

/// Require root or user ownership and no shared writers, even with a sticky bit.
fn check_ancestor_access(
    directory: &Path,
    path: &Path,
    owner: Uid,
    mode: Mode,
    user: Uid,
) -> Result<(), CaError> {
    let problem = if owner != user && !owner.is_root() {
        AncestorProblem::OtherOwner
    } else if mode.intersects(Mode::WGRP | Mode::WOTH) {
        AncestorProblem::SharedWrite
    } else {
        return Ok(());
    };
    Err(CaError::UnsafeAncestor {
        directory: directory.to_owned(),
        path: path.to_owned(),
        problem,
    })
}

/// Require the CA directory to belong to the user and grant no shared access.
fn check_directory_access(path: &Path, owner: Uid, mode: Mode, user: Uid) -> Result<(), CaError> {
    let problem = if owner != user {
        DirectoryProblem::OtherOwner
    } else if mode.intersects(NON_OWNER_PERMISSIONS) {
        DirectoryProblem::SharedAccess
    } else {
        return Ok(());
    };
    Err(CaError::UnsafeDirectory {
        path: path.to_owned(),
        problem,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    // Testing the check with another owner does not need root.
    #[test]
    fn directories_owned_by_another_user_are_refused() {
        let user = Uid::from_raw(1000);
        let other = Uid::from_raw(1001);
        let ancestor = Path::new("/runtime");
        let path = Path::new("/runtime/default");
        assert!(
            matches!(
                check_directory_access(path, other, Mode::RWXU, user),
                Err(CaError::UnsafeDirectory {
                    path: refused,
                    problem: DirectoryProblem::OtherOwner,
                }) if refused == path
            ),
            "the CA directory must not belong to another user"
        );
        check_directory_access(path, user, Mode::RWXU, user)
            .expect("the CA directory may belong to the current user");
        let shared_read = Mode::RWXU | Mode::RGRP | Mode::XGRP | Mode::ROTH | Mode::XOTH;
        assert!(
            matches!(
                check_ancestor_access(ancestor, path, other, shared_read, user),
                Err(CaError::UnsafeAncestor {
                    directory,
                    path: refused,
                    problem: AncestorProblem::OtherOwner,
                }) if directory == ancestor && refused == path
            ),
            "an ancestor must not belong to an unrelated user"
        );
        check_ancestor_access(ancestor, path, Uid::ROOT, shared_read, user)
            .expect("ancestors may belong to root");
        check_ancestor_access(ancestor, path, user, Mode::RWXU, user)
            .expect("ancestors may belong to the current user");
    }
}
