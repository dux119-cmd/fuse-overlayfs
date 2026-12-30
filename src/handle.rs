// SPDX-License-Identifier: GPL-2.0-or-later
//
// Open file handles.  With lazy_copyup, handles on lower-layer files are
// tracked so that they can be moved to the upper file after a copy-up.

use crate::error::FsResult;
use crate::node::NodeId;
use parking_lot::{Mutex, RwLock};
use rustc_hash::FxHashMap;
use std::os::fd::OwnedFd;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Weak};

/// Where a handle opened on a lower layer comes from.
#[derive(Clone, Copy)]
pub struct LowerOrigin {
    pub node_id: NodeId,
    /// Flags to open the upper file with once it exists.
    pub flags: i32,
}

pub struct OpenFile {
    fd: RwLock<Arc<OwnedFd>>,
    lower: Option<LowerOrigin>,
    on_lower: AtomicBool,
}

impl OpenFile {
    pub fn new(fd: OwnedFd) -> Self {
        OpenFile {
            fd: RwLock::new(Arc::new(fd)),
            lower: None,
            on_lower: AtomicBool::new(false),
        }
    }

    pub fn on_lower(fd: OwnedFd, origin: LowerOrigin) -> Self {
        OpenFile {
            lower: Some(origin),
            on_lower: AtomicBool::new(true),
            ..Self::new(fd)
        }
    }

    pub fn fd(&self) -> Arc<OwnedFd> {
        Arc::clone(&self.fd.read())
    }

    /// The origin, for as long as the handle still refers to the lower file.
    pub fn lower_origin(&self) -> Option<LowerOrigin> {
        self.lower.filter(|_| self.on_lower.load(Ordering::Acquire))
    }

    fn move_to(&self, fd: OwnedFd) {
        *self.fd.write() = Arc::new(fd);
        self.on_lower.store(false, Ordering::Release);
    }
}

/// Handles that still refer to a lower file, by node.
#[derive(Default)]
pub struct LowerHandles(Mutex<FxHashMap<NodeId, Vec<Weak<OpenFile>>>>);

impl LowerHandles {
    pub fn register(&self, file: &Arc<OpenFile>) {
        let Some(origin) = file.lower_origin() else {
            return;
        };
        let mut map = self.0.lock();
        let files = map.entry(origin.node_id).or_default();
        files.retain(|f| f.strong_count() > 0);
        files.push(Arc::downgrade(file));
    }

    pub fn has_writer(&self, node_id: NodeId) -> bool {
        self.0.lock().get(&node_id).is_some_and(|files| {
            files
                .iter()
                .filter_map(Weak::upgrade)
                .filter_map(|f| f.lower_origin())
                .any(|o| o.flags & libc::O_ACCMODE != libc::O_RDONLY)
        })
    }

    /// Move every handle on `node_id` to the file returned by `open`.
    /// On error the remaining handles stay registered, so this can be retried.
    pub fn move_to_upper(
        &self,
        node_id: NodeId,
        open: impl Fn(i32) -> FsResult<OwnedFd>,
    ) -> FsResult<()> {
        let mut map = self.0.lock();
        let Some(files) = map.get(&node_id) else {
            return Ok(());
        };
        for file in files.iter().filter_map(Weak::upgrade) {
            if let Some(origin) = file.lower_origin() {
                file.move_to(open(origin.flags)?);
            }
        }
        map.remove(&node_id);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::error::FsError;
    use crate::node::{NodeArena, OvlNode};
    use std::os::fd::AsRawFd;

    fn null_fd() -> OwnedFd {
        std::fs::File::open("/dev/null").unwrap().into()
    }

    fn lower_file(flags: i32) -> (Arc<OpenFile>, NodeId) {
        let node_id = NodeArena::new().insert(OvlNode::new(b"f".to_vec(), 1, 0, 0, false));
        let origin = LowerOrigin { node_id, flags };
        (Arc::new(OpenFile::on_lower(null_fd(), origin)), node_id)
    }

    #[test]
    fn test_move_to_upper_replaces_fd() {
        let handles = LowerHandles::default();
        let (file, node_id) = lower_file(libc::O_RDWR);
        handles.register(&file);
        let old = file.fd().as_raw_fd();
        let held = file.fd();
        assert!(handles.has_writer(node_id));
        handles.move_to_upper(node_id, |_| Ok(null_fd())).unwrap();
        assert!(file.lower_origin().is_none());
        assert_ne!(file.fd().as_raw_fd(), old);
        assert_eq!(held.as_raw_fd(), old);
        assert!(!handles.has_writer(node_id));
    }

    #[test]
    fn test_move_to_upper_can_be_retried() {
        let handles = LowerHandles::default();
        let (file, node_id) = lower_file(libc::O_RDWR);
        handles.register(&file);
        let failed = handles.move_to_upper(node_id, |_| Err(FsError(libc::EMFILE)));
        assert!(failed.is_err());
        assert!(file.lower_origin().is_some());
        handles.move_to_upper(node_id, |_| Ok(null_fd())).unwrap();
        assert!(file.lower_origin().is_none());
    }

    #[test]
    fn test_readers_and_closed_handles_are_not_writers() {
        let handles = LowerHandles::default();
        let (reader, node_id) = lower_file(libc::O_RDONLY);
        handles.register(&reader);
        assert!(!handles.has_writer(node_id));
        let (writer, node_id) = lower_file(libc::O_WRONLY);
        handles.register(&writer);
        drop(writer);
        assert!(!handles.has_writer(node_id));
    }
}
