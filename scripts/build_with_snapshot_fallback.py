#!/usr/bin/env python3
"""Retry an image build with a verified cache of its pinned Ubuntu snapshot."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import suppress
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
import fcntl
from functools import partial
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import ipaddress
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import threading
from urllib.parse import quote, unquote

from build_low_level import (
    INDEXES, POCKETS, ROOT, archive_checksums, download, matches, package_checksums, package_urls,
)


SNAPSHOT_HOST = "snapshot.ubuntu.com"
KEYRING = "/usr/share/keyrings/ubuntu-archive-keyring.gpg"
RELEASE_CHECKSUMS = {
    "20260714T000000Z": {
        "noble": "cdb2f31d809f589719a53c6ad15f255b27569c4059542ada282aaa21b8e164b0",
        "noble-updates": "5410c6135e698d2cb2caaef347448f18e6d4d4b3de02658cc9e158c1306530b8",
        "noble-security": "d3237ce1e939e154c41362c722c4778e7af2cdf946f2a711aae58c9ef3ee3509",
    },
}
UBUNTU_FAILURE = re.compile(
    r"snapshot\.ubuntu\.com unavailable:|"
    r"(?:Failed to fetch|Couldn't download).*snapshot\.ubuntu\.com|"
    r"Couldn't download packages:|"
    r"Failed to fetch http://(?:archive|security)\.ubuntu\.com/ubuntu/"
)


def build(command):
    unavailable = False
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, errors="replace") as process:
        for line in process.stdout:
            print(line, end="", flush=True)
            unavailable |= bool(UBUNTU_FAILURE.search(line))
        return process.wait(), unavailable


class SnapshotCache:
    def __init__(self, snapshot, directory, seed):
        self.snapshot = snapshot
        self.cutoff = datetime.strptime(snapshot, "%Y%m%dT%H%M%SZ").replace(tzinfo=timezone.utc)
        self.directory = directory / snapshot
        self.seed = seed / snapshot if seed else None
        self.upstream = f"https://{SNAPSHOT_HOST}/ubuntu/{snapshot}"
        try:
            addresses = socket.getaddrinfo(SNAPSHOT_HOST, 443, family=socket.AF_INET, type=socket.SOCK_STREAM)
        except socket.gaierror:
            addresses = []
        self.addresses = sorted({entry[4][0] for entry in addresses})
        self.locks = [threading.Lock() for _ in range(64)]
        self.indexes = {}
        self.by_hash = {}
        self.packages = {}

    def verify_release(self, release, suite, digest):
        if digest and not matches(release, digest):
            raise RuntimeError(f"Pinned InRelease checksum mismatch for {suite}")
        subprocess.run(["gpgv", "--keyring", KEYRING, str(release)], check=True)
        metadata = release.read_text()
        date = re.search(r"^Date: (.+)$", metadata, re.M)
        if (f"\nSuite: {suite}\n" not in metadata or not date
                or parsedate_to_datetime(date[1]) > self.cutoff):
            raise RuntimeError(f"InRelease metadata does not match {suite} at {self.snapshot}")

    def prepare_indexes(self, suite):
        release_name = f"dists/{suite}/InRelease"
        release = self.directory / release_name
        digest = RELEASE_CHECKSUMS.get(self.snapshot, {}).get(suite)
        if release.is_file() and (digest is None or matches(release, digest)):
            self.verify_release(release, suite, digest)
        else:
            candidate = release.with_name(".InRelease.candidate")
            seed_release = self.seed / release_name if self.seed and digest else None
            if seed_release and seed_release.is_file() and matches(seed_release, digest):
                release.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(seed_release, candidate)
            else:
                download([f"{self.upstream}/{release_name}"], candidate, digest,
                         snapshot_addresses=self.addresses)
            self.verify_release(candidate, suite, digest)
            candidate.replace(release)
        checksums = archive_checksums(release)
        for index in INDEXES:
            self.fetch(f"dists/{suite}/{index}", checksums[index])
        return {f"dists/{suite}/{path}": digest for path, digest in checksums.items()}

    def prepare(self):
        with ThreadPoolExecutor(max_workers=3) as pool:
            for checksums in pool.map(self.prepare_indexes, POCKETS):
                self.indexes.update(checksums)
        for path, digest in self.indexes.items():
            parent = path.rsplit("/", 1)[0]
            self.by_hash[f"{parent}/by-hash/SHA256/{digest}"] = path
        self.packages = package_checksums(self.directory)

    def fetch(self, relative, digest=None):
        target = self.directory / relative
        with self.locks[hash(relative) % len(self.locks)]:
            if target.is_file() and (digest is None or matches(target, digest)):
                return target
            if self.seed:
                seed_file = self.seed / relative
                if digest and relative.startswith("dists/") and not seed_file.is_file():
                    seed_file = seed_file.parent / "by-hash" / "SHA256" / digest
                if digest and seed_file.is_file() and matches(seed_file, digest):
                    target.parent.mkdir(parents=True, exist_ok=True)
                    partial_file = target.with_name(f".{target.name}.partial")
                    shutil.copyfile(seed_file, partial_file)
                    partial_file.replace(target)
                    return target
            upstream = f"{self.upstream}/{quote(relative, safe='/')}"
            if relative.startswith("pool/"):
                urls = package_urls(self.upstream, relative)
            else:
                urls = [upstream]
                if digest:
                    parent = relative.rsplit("/", 1)[0]
                    urls.insert(0, f"{self.upstream}/{parent}/by-hash/SHA256/{digest}")
            download(urls, target, digest, retries=0, snapshot_addresses=self.addresses)
            return target

    def file(self, relative):
        relative = self.by_hash.get(relative, relative)
        if relative.startswith("pool/"):
            digest = self.packages.get(relative)
            if digest is None:
                raise FileNotFoundError(relative)
        elif relative.startswith("dists/"):
            digest = self.indexes.get(relative)
            if digest is None and not re.fullmatch(
                    r"dists/(?:noble|noble-updates|noble-security)/(?:InRelease|Release|Release\.gpg)", relative):
                raise FileNotFoundError(relative)
        else:
            raise FileNotFoundError(relative)
        return self.fetch(relative, digest)


class SnapshotHandler(BaseHTTPRequestHandler):
    def __init__(self, *args, cache, **kwargs):
        self.cache = cache
        super().__init__(*args, **kwargs)

    def do_GET(self):
        with suppress(BrokenPipeError, ConnectionResetError):
            self.serve_snapshot(send_body=True)

    def do_HEAD(self):
        with suppress(BrokenPipeError, ConnectionResetError):
            self.serve_snapshot(send_body=False)

    def serve_snapshot(self, send_body):
        path = unquote(self.path)
        prefix = f"/ubuntu/{self.cache.snapshot}/"
        relative = path.removeprefix(prefix)
        if (not path.startswith(prefix) or not re.fullmatch(r"[a-zA-Z0-9._+~/:-]+", relative)
                or set(relative.split("/")) & {"", ".", ".."}):
            self.send_error(404)
            return
        try:
            file = self.cache.file(relative)
        except FileNotFoundError:
            self.send_error(404)
            return
        except (OSError, RuntimeError) as error:
            self.log_error("%s", error)
            self.send_error(502)
            return
        self.send_response(200)
        self.send_header("Content-Length", str(file.stat().st_size))
        self.end_headers()
        if send_body:
            with file.open("rb") as source:
                shutil.copyfileobj(source, self.wfile)

    def log_request(self, code="-", size="-"):
        if code != 200:
            super().log_request(code, size)


def retry_with_mirror(command, cache):
    cache.prepare()
    gateway = subprocess.check_output(
        ["docker", "network", "inspect", "bridge", "--format", "{{(index .IPAM.Config 0).Gateway}}"],
        text=True,
    ).strip()
    ipaddress.IPv4Address(gateway)
    with ThreadingHTTPServer((gateway, 0), partial(SnapshotHandler, cache=cache)) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            mirror_url = f"http://{gateway}:{server.server_port}/ubuntu"
            status, _ = build([*command[:-1], "--build-arg", f"APT_SNAPSHOT_MIRROR={mirror_url}", command[-1]])
            return status
        finally:
            server.shutdown()
            worker.join()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    cache_default = Path(os.environ.get("XDG_CACHE_HOME", str(Path.home() / ".cache")))
    parser.add_argument("--cache-dir", type=Path, default=cache_default / "sp-vm/image-apt-mirror")
    parser.add_argument("--seed-mirror", type=Path)
    parser.add_argument("--no-fallback", action="store_true")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if command[:3] != ["docker", "buildx", "build"]:
        parser.error("Provide a docker buildx build command after --, with the build context last")
    snapshot = re.search(
        r"^ARG UBUNTU_SNAPSHOT_ID=(\d{8}T\d{6}Z)$", (ROOT / "src/Dockerfile").read_text(), re.M)[1]
    for argument in command:
        if argument.startswith(("UBUNTU_SNAPSHOT_ID=", "--build-arg=UBUNTU_SNAPSHOT_ID=")):
            snapshot = argument.rsplit("=", 1)[-1]
    if not re.fullmatch(r"\d{8}T\d{6}Z", snapshot):
        parser.error("Invalid Ubuntu snapshot timestamp")

    status, unavailable = build(command)
    if not status or not unavailable or args.no_fallback:
        return status

    print(f"Retrying the image build with the pinned Ubuntu cache for {snapshot}", flush=True)
    cache = SnapshotCache(snapshot, args.cache_dir, args.seed_mirror)
    cache.directory.mkdir(parents=True, exist_ok=True)
    with (cache.directory / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return retry_with_mirror(command, cache)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
