#!/bin/bash
# Operations through an fd must keep working after its file is unlinked
# or replaced by a rename, with and without the writeback cache.

set -euo pipefail

TESTDIR=$(mktemp -d /tmp/test-unlinked-open.XXXXXX)
cleanup() {
    cd /
    umount "$TESTDIR/merged" 2>/dev/null || true
    rm -rf "$TESTDIR"
}
trap cleanup EXIT
cd "$TESTDIR"

cat > check.py <<'PY'
import os

def write(path, data):
    with open(path, "wb") as f:
        f.write(data)

def read(path):
    with open(path, "rb") as f:
        return f.read()

def unlink(path):
    os.unlink(path)

def replace(path):
    write("merged/new", b"other")
    os.rename("merged/new", path)

def check(remove, origin):
    path = f"merged/{origin}-{remove.__name__}"
    if origin == "upper":
        write(path, b"aaaa")
    fd = os.open(path, os.O_RDWR)
    remove(path)

    assert os.fstat(fd).st_nlink == 0
    os.pwrite(fd, b"b", 0)
    os.fsync(fd)
    os.ftruncate(fd, 3)
    os.fchmod(fd, 0o600)
    os.utime(fd, (1, 1))
    st = os.fstat(fd)
    assert (st.st_size, st.st_mode & 0o777, st.st_mtime) == (3, 0o600, 1)
    assert os.pread(fd, 8, 0) == b"baa"

    # A new file under the old name is not affected. Upper files only:
    # recreating a lower name that is still open fails with EBADF, a separate bug.
    if origin == "upper":
        if not os.path.exists(path):
            write(path, b"other")
        before = read(path)
        os.ftruncate(fd, 1)
        os.fchmod(fd, 0o400)
        assert read(path) == before
        assert os.stat(path).st_mode & 0o777 != 0o400
    os.close(fd)

for remove in (unlink, replace):
    for origin in ("lower", "upper"):
        check(remove, origin)
PY

for writeback in 0 1; do
    echo "=== writeback=$writeback ==="
    rm -rf lower upper workdir merged
    mkdir lower upper workdir merged
    printf aaaa > lower/lower-unlink
    printf aaaa > lower/lower-replace
    # passthrough would turn the writeback cache off
    FUSE_OVERLAYFS_NO_PASSTHROUGH=1 fuse-overlayfs \
        -o "lowerdir=lower,upperdir=upper,workdir=workdir,timeout=0,writeback=$writeback" merged
    python3 check.py
    umount merged
    # hidden copies are dropped once the kernel forgets the inodes
    test -z "$(find workdir -type f)"
done
