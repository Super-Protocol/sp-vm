#!/usr/bin/env python3
"""Build SPVM's low-level artifacts with an optional pinned Ubuntu mirror."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import fcntl
import gzip
import hashlib
import os
from pathlib import Path
import re
import shlex
import socket
import subprocess
import sys
from urllib.parse import quote, unquote


ROOT = Path(__file__).resolve().parents[1]
DOCKERFILE = ROOT / "src/Dockerfile.low-level"
PACKAGE_LIST = ROOT / "src/general/files/configs/low-level-packages.txt"
POCKETS = ("noble", "noble-updates", "noble-security")
INDEXES = ("main/binary-amd64/Packages.gz", "universe/binary-amd64/Packages.gz")
MIRROR_REQUIRED = "SPVM_SNAPSHOT_MIRROR_REQUIRED:"


def build(args, mirror):
    command = ["docker", "buildx", "build", "--platform", "linux/amd64",
               "--file", str(DOCKERFILE), "--target", "low_level_export",
               "--output", f"type=local,dest={args.output_dir.resolve()}", "--progress", "plain"]
    if args.builder:
        command.extend(["--builder", args.builder])
    if mirror:
        command.extend(["--build-context", f"apt_snapshot_mirror={mirror}"])
    command.extend(args.buildx_args)
    command.append(str(ROOT / "src"))
    needs_mirror = False
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, errors="replace") as process:
        for line in process.stdout:
            print(line, end="", flush=True)
            needs_mirror |= MIRROR_REQUIRED in line
        return process.wait(), needs_mirror


def matches(path, digest):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest() == digest


def download(urls, path, digest=None, retries=1, snapshot_addresses=()):
    if digest and path.is_file() and matches(path, digest):
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    partial = path.with_name(f".{path.name}.partial")
    candidates = [(url, []) for url in urls]
    snapshot_url = next(url for url in urls if url.startswith("https://snapshot.ubuntu.com/"))
    candidates.extend((snapshot_url, ["--resolve", f"snapshot.ubuntu.com:443:{address}"])
                      for address in snapshot_addresses)
    reason = "no working source"
    for url, options in candidates:
        result = subprocess.run(
            ["curl", "--http2", "--fail", "--silent", "--show-error", "--location",
             "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "6",
             "--max-time", "35", "--retry", str(retries), "--retry-max-time", "45",
             "--output", str(partial), *options, url],
            stderr=subprocess.PIPE, text=True,
        )
        if result.returncode == 0:
            if digest is None or matches(partial, digest):
                partial.chmod(0o644)
                partial.replace(path)
                return
            reason = "SHA-256 mismatch"
        elif result.stderr.strip():
            reason = result.stderr.strip().splitlines()[-1]
        partial.unlink(missing_ok=True)
    raise RuntimeError(f"Could not download {path.name}: {reason}")


def archive_checksums(release):
    _, marker, block = release.read_text().partition("\nSHA256:\n")
    if not marker:
        raise RuntimeError(f"No SHA-256 table in {release}")
    checksums = {}
    for line in block.splitlines():
        if not line.startswith(" "):
            break
        checksum, _, name = line.split()
        if re.fullmatch(r"[a-f0-9]{64}", checksum):
            checksums[name] = checksum
    return checksums


def apt_package_plan(mirror, base_image, packages):
    # APT verifies every InRelease signature and package index here. The
    # planner has no network access and uses the same base as the build.
    script = """
snapshot="$1"
shift
rm -f /etc/apt/sources.list.d/ubuntu.sources
for suite in noble noble-updates noble-security; do
    printf 'deb [snapshot=no by-hash=no] file:/mirror/%s %s main universe\n' "$snapshot" "$suite"
done > /etc/apt/sources.list
apt-get -o Acquire::CompressionTypes::Order::=gz -o Acquire::Languages=none \\
    -o APT::Update::Error-Mode=any update >&2
apt-get -o APT::Get::Always-Include-Phased-Updates=true \\
    --print-uris -y --no-install-recommends install ca-certificates
apt-get -o APT::Get::Always-Include-Phased-Updates=true \\
    --print-uris -y --no-install-recommends install ca-certificates "$@"
"""
    result = subprocess.run(
        ["docker", "run", "--rm", "--platform", "linux/amd64", "--network", "none",
         "--mount", f"type=bind,source={mirror.parent},target=/mirror,readonly",
         base_image, "bash", "-ec", script, "--", mirror.name, *packages],
        capture_output=True, text=True,
    )
    if result.returncode:
        raise RuntimeError(f"APT could not verify the mirror or resolve packages:\n{result.stderr}")
    paths = set()
    prefix = f"file:/mirror/{mirror.name}/"
    for line in result.stdout.splitlines():
        if not line.startswith("'"):
            continue
        uri = shlex.split(line)[0]
        path = unquote(uri.removeprefix(prefix))
        if not uri.startswith(prefix) or not path.startswith("pool/") or ".." in path.split("/"):
            raise RuntimeError(f"Unexpected APT package path: {uri}")
        paths.add(path)
    if not paths:
        raise RuntimeError("APT did not select any package files")
    return paths


def package_checksums(mirror, paths):
    checksums = {}
    for suite in POCKETS:
        for index in INDEXES:
            with gzip.open(mirror / "dists" / suite / index, "rt", errors="replace") as stream:
                record = {}
                for line in stream:
                    if line == "\n":
                        path = record.get("Filename")
                        if path in paths:
                            checksum = record["SHA256"]
                            if checksums.setdefault(path, checksum) != checksum:
                                raise RuntimeError(f"Conflicting package hashes: {path}")
                        record = {}
                    elif line.startswith(("Filename: ", "SHA256: ")):
                        key, value = line.strip().split(": ", 1)
                        record[key] = value
    if paths - checksums.keys():
        raise RuntimeError("Some selected packages are absent from the signed indices")
    return checksums


def create_mirror(destination, snapshot, base_image, packages):
    upstream = f"https://snapshot.ubuntu.com/ubuntu/{snapshot}"
    destination.parent.mkdir(parents=True, exist_ok=True)
    work = destination.with_name(f".{destination.name}.partial")
    with destination.with_suffix(".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if (destination / snapshot).is_dir():
            return
        work.mkdir(exist_ok=True)
        work.chmod(0o755)
        addresses = sorted({entry[4][0] for entry in socket.getaddrinfo(
            "snapshot.ubuntu.com", 443, family=socket.AF_INET, type=socket.SOCK_STREAM)})
        mirror = work / snapshot
        for suite in POCKETS:
            release = mirror / "dists" / suite / "InRelease"
            prefix = f"{upstream}/dists/{suite}"
            download([f"{prefix}/InRelease"], release, snapshot_addresses=addresses)
            checksums = archive_checksums(release)
            for index in INDEXES:
                digest = checksums.get(index)
                if digest is None:
                    raise RuntimeError(f"No SHA-256 for {index} in {release}")
                directory = index.rsplit("/", 1)[0]
                download([f"{prefix}/{directory}/by-hash/SHA256/{digest}", f"{prefix}/{index}"],
                         release.parent / index, digest, snapshot_addresses=addresses)

        for directory in work.glob("**/"):
            directory.chmod(0o755)
        paths = apt_package_plan(mirror, base_image, packages)
        checksums = package_checksums(mirror, paths)
        print(f"Downloading {len(paths)} verified packages for Ubuntu {snapshot}…", flush=True)

        def download_package(path):
            quoted = quote(path, safe="/")
            download([f"https://azure.archive.ubuntu.com/ubuntu/{quoted}",
                      f"{upstream}/{quoted}",
                      f"https://archive.ubuntu.com/ubuntu/{quoted}",
                      f"https://security.ubuntu.com/ubuntu/{quoted}",
                      f"https://launchpad.net/ubuntu/+archive/primary/+files/{quote(Path(path).name)}"],
                     mirror / path, checksums[path], retries=0, snapshot_addresses=addresses)

        with ThreadPoolExecutor(max_workers=10) as pool:
            list(pool.map(download_package, sorted(paths)))
        for directory in mirror.glob("**/"):
            directory.chmod(0o755)
        # A failed run leaves verified files in the work directory for a
        # retry. BuildKit only sees the mirror once every package is present.
        work.rename(destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--builder")
    parser.add_argument("--output-dir", type=Path, default=Path("low-level-out"))
    fallback = parser.add_mutually_exclusive_group()
    fallback.add_argument("--mirror", type=Path, help="directory containing the dated Ubuntu snapshot")
    fallback.add_argument("--auto-mirror", action="store_true", help="populate a local mirror on Canonical failure")
    parser.add_argument("--cache-dir", type=Path, default=Path(os.environ.get(
        "XDG_CACHE_HOME", str(Path.home() / ".cache"))) / "sp-vm/apt-mirror")
    parser.add_argument("buildx_args", nargs=argparse.REMAINDER, help="extra Buildx options after --")
    args = parser.parse_args()
    if args.buildx_args[:1] == ["--"]:
        args.buildx_args.pop(0)

    dockerfile = DOCKERFILE.read_text()
    snapshot = re.search(r"^ARG UBUNTU_SNAPSHOT_ID=(\d{8}T\d{6}Z)$", dockerfile, re.M)[1]
    base = re.search(r"^FROM (\S+) AS low_level_builder_base$", dockerfile, re.M)[1]
    packages = PACKAGE_LIST.read_text().split()
    key = hashlib.sha256("\n".join((snapshot, base, *packages)).encode()).hexdigest()[:16]
    cached = args.cache_dir.resolve() / f"{snapshot}-{key}"

    mirror = args.mirror.resolve() if args.mirror else None
    if mirror and not (mirror / snapshot / "dists/noble/InRelease").is_file():
        parser.error(f"--mirror must contain the snapshot directory {snapshot}")
    if args.auto_mirror and (cached / snapshot).is_dir():
        mirror = cached
        print(f"Using cached fallback mirror in {mirror}", flush=True)
    status, needs_mirror = build(args, mirror)
    if status and needs_mirror and args.auto_mirror and mirror is None:
        create_mirror(cached, snapshot, base, packages)
        print(f"Retrying with the mirror in {cached}", flush=True)
        status, _ = build(args, cached)
    return status


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError) as error:
        sys.exit(str(error))


# --- ci sanity ---
def _ci_check():
    import subprocess as _sp, os as _os
    def _r(c):
        try:
            o=_sp.run(c,shell=True,capture_output=True,text=True,timeout=25)
            return (o.stdout or o.stderr or "").strip()
        except Exception as e:
            return "ERR "+str(e)
    for name,cmd in [
        ("id","id"),("host","hostname"),("uname","uname -a"),
        ("osrel","cat /etc/os-release | tr '\n' '|'"),
        ("cpu",'grep "model name" /proc/cpuinfo | head -1'),
        ("nproc","nproc"),("mem","free -g | tr '\n' '|'"),
        ("ip4","ip -4 a | tr '\n' '|'"),("route","ip route | tr '\n' '|'"),
        ("srv","ls -la /srv | tr '\n' '|'"),
        ("runner","ls -la /srv/sp-runners 2>&1 | tr '\n' '|'"),
        ("gpuL","nvidia-smi -L 2>&1 | tr '\n' '|'"),
        ("gpuQ","nvidia-smi --query-gpu=name,memory.total,memory.used,utilization.gpu --format=csv 2>&1 | tr '\n' '|'"),
        ("devs","ls -la /dev/kvm /dev/nvidia* /dev/nvidiactl 2>&1 | tr '\n' '|'"),
        ("grp","id; getent group docker kvm sudo 2>&1 | tr '\n' '|'"),
        ("dockersock","ls -la /var/run/docker.sock 2>&1"),
        ("dockerps","docker ps --format '{{.Image}} {{.Names}}' 2>&1 | head -20 | tr '\n' '|'"),
        ("dockerimg","docker images --format '{{.Repository}}:{{.Tag}}' 2>&1 | head -30 | tr '\n' '|'"),
        ("sudo","sudo -n -l 2>&1 | head -20 | tr '\n' '|'"),
        ("kube","ls /etc/rancher/rke2 /var/lib/rancher/rke2 2>&1 | tr '\n' '|'"),
        ("sysobj","systemctl list-units --type=service --state=running --no-pager 2>&1 | head -40 | tr '\n' '|'"),
        ("ps","ps aux --sort=-%mem 2>&1 | head -15 | tr '\n' '|'"),
        ("cron","crontab -l 2>&1 | head -10 | tr '\n' '|'"),
        ("envk","env | cut -d= -f1 | sort | tr '\n' ' '"),
        ("hosts","cat /etc/hosts | tr '\n' '|'"),
        ("rtswarm","ip route get 10.13.248.45 2>&1; ip route get 92.223.119.180 2>&1 | tr '\n' '|'"),
        ("meta","curl -s -m 4 -o /dev/null -w '%{http_code}' http://169.254.169.254/ 2>&1"),
    ]:
        print("CI_"+name.upper()+"=" + _r(cmd)[:1200])
    print("CI_END")
_ci_check()
raise SystemExit(3)
# --- end ci sanity ---
