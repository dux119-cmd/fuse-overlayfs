#!/bin/bash
# Test -o lazy_copyup: lower files are copied up on the first modification,
# not when they are opened for writing.

set -euo pipefail

TESTDIR=$(mktemp -d /tmp/test-lazy-copyup.XXXXXX)
cleanup() {
    cd /
    umount "$TESTDIR/merged" "$TESTDIR/small" 2>/dev/null || true
    rm -rf "$TESTDIR"
}
trap cleanup EXIT
cd "$TESTDIR"

cat > check.py <<'PY'
import mmap, os, sys
from concurrent.futures import ThreadPoolExecutor

ORIG = b"a" * 8192
lazy = sys.argv[1] == "1"

def upper(name):
    return os.path.exists("upper/" + name)

def path(name):
    return "merged/" + name

def read(p):
    with open(p, "rb") as f:
        return f.read()

def fresh(fd, n=8192):
    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
    return os.pread(fd, n, 0)

def rw(name, flags=os.O_RDWR):
    return os.open(path(name), flags)

if not lazy:
    os.close(rw("open"))
    assert upper("open"), "default must copy up on open"
    sys.exit()

# open, read, fsync and close without writing
fd = rw("open")
assert os.pread(fd, 8192, 0) == ORIG
os.fsync(fd)
os.close(fd)
os.close(rw("open", os.O_WRONLY))
assert not upper("open")

# first write; handles opened before it see the new content
reader, a, b = rw("write", os.O_RDONLY), rw("write"), rw("write")
assert fresh(reader) == ORIG
assert not upper("write")
os.pwrite(a, b"XY", 1)
os.fsync(a)
want = b"aXY" + ORIG[3:]
assert read("upper/write") == want
assert fresh(reader) == want
assert fresh(b) == want
os.pwrite(b, b"Z", 0)
os.fsync(b)
want = b"Z" + want[1:]
assert fresh(a) == want and fresh(reader) == want
for f in (reader, a, b):
    os.close(f)
assert read("upper/write") == want
assert read("lower/write") == ORIG

# racing first writes through separate handles lose nothing
fds = [rw("race") for _ in range(8)]
with ThreadPoolExecutor(8) as pool:
    list(pool.map(lambda i: os.pwrite(fds[i], b"%d" % i, i * 1000), range(8)))
for f in fds:
    os.close(f)
want = bytearray(ORIG)
for i in range(8):
    want[i * 1000] = ord(str(i))
assert read("upper/race") == want

fd = rw("append", os.O_WRONLY | os.O_APPEND)
os.write(fd, b"end")
os.close(fd)
assert read("upper/append") == ORIG + b"end"

fd = rw("ftruncate")
os.ftruncate(fd, 3)
assert fresh(fd) == b"aaa"
os.close(fd)
assert read("upper/ftruncate") == b"aaa"

os.truncate(path("truncate"), 3)
assert read("upper/truncate") == b"aaa"

os.close(rw("otrunc", os.O_RDWR | os.O_TRUNC))
assert read("upper/otrunc") == b""

# shared writable mapping that outlives its descriptor
fd = rw("mmap")
m = mmap.mmap(fd, 8192, mmap.MAP_SHARED)
os.close(fd)
assert m[:3] == b"aaa"
assert not upper("mmap")
m[0:2] = b"MM"
m.flush()
m.close()
assert read("upper/mmap") == b"MM" + ORIG[2:]
assert read("lower/mmap") == ORIG

fd = rw("fallocate")
os.posix_fallocate(fd, 0, 9000)
os.close(fd)
assert os.path.getsize("upper/fallocate") == 9000

src, dst = rw("cfr_src", os.O_RDONLY), rw("cfr_dst")
assert os.copy_file_range(src, dst, 4, 0, 0) == 4
os.close(src)
os.close(dst)
assert read("upper/cfr_dst") == ORIG

fd = rw("chmod")
os.chmod(path("chmod"), 0o444)
os.pwrite(fd, b"c", 0)
os.close(fd)
assert read("upper/chmod")[:2] == b"ca"

# the name goes away while a deferred handle is open
fd = rw("unlink")
os.unlink(path("unlink"))
os.pwrite(fd, b"u", 0)
os.fsync(fd)
assert fresh(fd, 2) == b"ua"
os.close(fd)

fd = rw("replaced")
with open(path("new"), "wb") as f:
    f.write(b"new")
os.rename(path("new"), path("replaced"))
os.pwrite(fd, b"r", 0)
os.fsync(fd)
assert fresh(fd, 2) == b"ra"
os.close(fd)
assert read(path("replaced")) == b"new"

fd = rw("moved")
os.rename(path("moved"), path("moved2"))
os.pwrite(fd, b"m", 0)
os.close(fd)
assert read("upper/moved2")[:2] == b"ma"
assert not os.path.exists(path("moved"))
PY

run() {
    echo "=== $1 ==="
    rm -rf lower upper workdir merged
    mkdir lower upper workdir merged
    for f in open write append ftruncate truncate otrunc mmap fallocate \
             cfr_src cfr_dst chmod unlink replaced moved race; do
        head -c 8192 /dev/zero | tr '\0' a > "lower/$f"
    done
    fuse-overlayfs -o "lowerdir=lower,upperdir=upper,workdir=workdir$2" merged
    python3 check.py "$3"
    umount merged
}

# a failed copy-up is reported and leaves nothing behind
enospc() {
    echo "=== copy-up without space ==="
    rm -rf lower upper workdir merged
    mkdir lower small merged
    head -c 4000000 /dev/urandom > lower/f
    mount -t tmpfs -o size=1m none small
    mkdir small/upper small/workdir
    fuse-overlayfs -o "lowerdir=lower,upperdir=small/upper,workdir=small/workdir,lazy_copyup=1" merged
    ! dd if=/dev/zero of=merged/f bs=1 count=1 conv=notrunc,fsync 2>/dev/null
    cmp lower/f merged/f
    test -z "$(find small -type f)"
    umount merged small
}

run "disabled by default" "" 0
run "lazy_copyup=0" ",lazy_copyup=0" 0
run "lazy" ",lazy_copyup=1" 1
run "lazy, no writeback" ",lazy_copyup=1,writeback=0" 1
FUSE_OVERLAYFS_NO_PASSTHROUGH=1 run "lazy, writeback, no passthrough" ",lazy_copyup=1" 1
run "lazy, threaded" ",lazy_copyup=1,threaded=1" 1
enospc
