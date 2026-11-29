// cspell:words chmodat ELOOP ENOTDIR fchmodat fstat geteuid mkdirat NOENT NOTDIR RDONLY rustix RWXU statat
//! Resolve a caller's base, verify each directory before entering it, and keep
//! the final descriptor so locking does not depend on reopening the same path.

use super::{
    DirectoryProblem, FsError, WalkPolicy,
    error::io_at,
    policy::{DirPolicy, Owner, Symlinks},
};
use rustix::{
    fs::{AtFlags, FileType, Mode, OFlags, fstat, mkdirat, open, openat, statat},
    io::Errno,
    process::{Uid, geteuid},
};
use std::{
    ffi::CString,
    fs::File,
    io,
    os::{fd::AsRawFd, unix::fs::MetadataExt},
    path::{Path, PathBuf},
};

/// A handle to the verified directory, even if its name is later replaced.
#[derive(Debug)]
pub struct PrivateDirectory {
    path: PathBuf,
    pub(super) file: File,
}

/// Accept `name` only as one plain directory entry name: no separators, `.`, `..` or NUL.
pub(super) fn validate_child_name(name: &str) -> Result<&str, FsError> {
    let path = Path::new(name);
    if path.file_name() != Some(path.as_os_str()) || name.contains('\0') {
        return Err(FsError::InvalidName(path.into()));
    }
    Ok(name)
}

impl PrivateDirectory {
    /// Follow the base to its canonical ancestors. Open or create each child
    /// under the last verified descriptor; each child must be a single name.
    pub fn open(base: &Path, children: &[&str], policy: WalkPolicy) -> Result<Self, FsError> {
        if children.is_empty() {
            return Err(FsError::InvalidName(PathBuf::new()));
        }
        for name in children {
            validate_child_name(name)?;
        }
        let mut path = fs_err::canonicalize(base).map_err(|e| {
            if e.kind() == io::ErrorKind::NotFound {
                FsError::UnsafeAncestor {
                    path: base.into(),
                    problem: DirectoryProblem::Missing,
                }
            } else {
                e.into()
            }
        })?;
        let user = geteuid();
        for ancestor in path.ancestors() {
            let metadata = fs_err::metadata(ancestor)?;
            policy
                .ancestors
                .check(
                    metadata.uid(),
                    Mode::from_raw_mode(metadata.mode() as _),
                    user,
                )
                .map_err(|problem| FsError::UnsafeAncestor {
                    path: ancestor.into(),
                    problem,
                })?;
        }
        let mut fd =
            open(&path, policy.ancestors.flags(), Mode::empty()).map_err(|e| io_at(&path, e))?;
        for name in children {
            path.push(name);
            let child = policy.owned.open_child(&fd, name, &path, user)?;
            let stat = fstat(&child).map_err(|e| io_at(&path, e))?;
            policy
                .owned
                .check(stat.st_uid, Mode::from_raw_mode(stat.st_mode), user)
                .map_err(|problem| FsError::UnsafeDirectory {
                    path: path.clone(),
                    problem,
                })?;
            fd = child;
        }
        Ok(Self {
            path,
            file: fd.into(),
        })
    }

    /// The canonical base followed by the verified child names.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Take an exclusive advisory lock on this directory's descriptor. This
    /// serializes concurrent users of the same directory until the returned handle drops.
    pub fn lock(self) -> Result<Self, FsError> {
        self.file.lock().map_err(|e| io_at(&self.path, e))?;
        Ok(self)
    }
}

impl DirPolicy {
    /// Check an opened directory's owner and permission bits against this policy.
    fn check(self, owner: u32, mode: Mode, user: Uid) -> Result<(), DirectoryProblem> {
        if owner != user.as_raw()
            && !(matches!(self.owner, Owner::UserOrRoot) && owner == Uid::ROOT.as_raw())
        {
            Err(DirectoryProblem::OtherOwner)
        } else if mode.intersects(self.forbidden) {
            Err(DirectoryProblem::ForbiddenPermissions)
        } else {
            Ok(())
        }
    }

    /// Open flags for a directory: no-follow when this policy refuses symlinks.
    fn flags(self) -> OFlags {
        let flags = OFlags::DIRECTORY | OFlags::RDONLY | OFlags::CLOEXEC;
        match self.symlinks {
            Symlinks::Follow => flags,
            Symlinks::Refuse => flags | OFlags::NOFOLLOW,
        }
    }

    /// Open or create a child. The walker verifies the owner and mode of the returned descriptor.
    fn open_child(
        self,
        parent: &rustix::fd::OwnedFd,
        name: &str,
        path: &Path,
        user: Uid,
    ) -> Result<rustix::fd::OwnedFd, FsError> {
        let open = || openat(parent, name, self.flags(), Mode::empty());
        let result = match open() {
            Err(Errno::NOENT) => {
                let mode = self.create.ok_or_else(|| FsError::UnsafeDirectory {
                    path: path.into(),
                    problem: DirectoryProblem::Missing,
                })?;
                match mkdirat(parent, name, mode) {
                    Ok(()) => {
                        // The umask may have removed owner read, so restore the mode before opening.
                        // rustix rejects no-follow chmodat on Linux; libc supports it.
                        let child = CString::new(name).expect("validated child name");
                        // SAFETY: parent and child remain valid for the duration of the call.
                        if unsafe {
                            libc::fchmodat(
                                parent.as_raw_fd(),
                                child.as_ptr(),
                                mode.as_raw_mode() as _,
                                libc::AT_SYMLINK_NOFOLLOW,
                            )
                        } != 0
                        {
                            return Err(io_at(path, io::Error::last_os_error()));
                        }
                        open()
                    }
                    Err(Errno::EXIST) => open(),
                    Err(e) => return Err(io_at(path, e)),
                }
            }
            result => result,
        };
        result.map_err(|e| {
            if matches!(e, Errno::ACCESS | Errno::NOTDIR | Errno::LOOP)
                && let Ok(stat) = statat(parent, name, AtFlags::SYMLINK_NOFOLLOW)
            {
                let problem = match FileType::from_raw_mode(stat.st_mode) {
                    FileType::Directory => self
                        .check(stat.st_uid, Mode::from_raw_mode(stat.st_mode), user)
                        .err(),
                    FileType::Symlink => Some(DirectoryProblem::Symlink),
                    _ => None,
                };
                if let Some(problem) = problem {
                    return FsError::UnsafeDirectory {
                        path: path.into(),
                        problem,
                    };
                }
            }
            io_at(path, e)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Unprivileged callers cannot create a fixture owned by another user.
    #[test]
    fn owner_rules_distinguish_root_from_an_unrelated_user() {
        let policy = WalkPolicy::PRIVATE;
        let user = Uid::from_raw(1000);
        for (rule, owner, expected) in [
            (policy.owned, 1000, Ok(())),
            (policy.owned, 0, Err(DirectoryProblem::OtherOwner)),
            (policy.owned, 1001, Err(DirectoryProblem::OtherOwner)),
            (policy.ancestors, 0, Ok(())),
            (policy.ancestors, 1001, Err(DirectoryProblem::OtherOwner)),
        ] {
            assert_eq!(rule.check(owner, Mode::RWXU, user), expected);
        }
    }
}
