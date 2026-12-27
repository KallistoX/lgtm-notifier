#!/usr/bin/env python3
"""Version names in a container registry. A name is set by storing the same manifest again under it, so nothing is built or
packed again. Lies in every public repo as .github/release/registry.py, the original is in our private repo for shared CI.

  registry.py images <name> <digest>             the image for each architecture: architecture, digest, image ID
  registry.py digest <name> <image name>         what this name points to, for example candidate-<commit>
  registry.py names <name> <version> <digest>    sets X.Y.Z, X.Y and X; prints overtaken=... and latest=...

Login: REGISTRY_USER and REGISTRY_TOKEN. `names` must never run twice at the same time for one repo.
"""
import base64
import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.request

TYPES = ("application/vnd.oci.image.index.v1+json", "application/vnd.docker.distribution.manifest.list.v2+json",
         "application/vnd.oci.image.manifest.v1+json", "application/vnd.docker.distribution.manifest.v2+json")
MAX_BYTES = 4 * 1024 * 1024


def key(version):
    return tuple(int(part) for part in version.split("."))


def short_names(versions):
    """{X.Y: version, X: version}: every short name and the version it belongs on."""
    names = {}
    for version in sorted(versions, key=key):
        major, minor, _ = version.split(".")
        names[f"{major}.{minor}"] = names[major] = version
    return names


def changes(version, digest, present):
    """What to set, in this order, as (name, digest). `present` is {name: digest} of what is out. Spec 4.6."""
    versions = {name: d for name, d in present.items() if re.fullmatch(r"\d+\.\d+\.\d+", name)}
    overtaken = version not in versions and any(key(v) > key(version) for v in versions)
    todo = []
    if not overtaken and version not in versions:
        versions[version] = digest
        todo.append((version, digest))          # first, because only this name shows other runs that the version is out
    for name, target in short_names(versions).items():
        if present.get(name) != versions[target]:
            todo.append((name, versions[target]))
    return todo, overtaken, not overtaken and version == max(versions, key=key)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class Registry:
    def __init__(self, name):
        self.host, self.repo = name.split("/", 1)
        self.base = f"{'http' if self.host.startswith(('localhost', '127.0.0.1')) else 'https'}://{self.host}"
        self.open = urllib.request.build_opener(NoRedirect).open
        self.headers = {}
        user, token = os.environ.get("REGISTRY_USER"), os.environ.get("REGISTRY_TOKEN")
        if token:
            basic = base64.b64encode(f"{user}:{token}".encode()).decode()
            url = f"{self.base}/token?service={self.host}&scope=repository:{self.repo}:pull,push"
            answer = self.open(urllib.request.Request(url, headers={"Authorization": f"Basic {basic}"}), timeout=30)
            self.headers = {"Authorization": f"Bearer {json.load(answer)['token']}"}

    def call(self, method, path, body=None, kind=None):
        request = urllib.request.Request(self.base + path, data=body, method=method, headers={**self.headers, "Accept": ", ".join(TYPES)})
        if kind:
            request.add_header("Content-Type", kind)
        with self.open(request, timeout=60) as answer:
            data = answer.read(MAX_BYTES + 1)
            if len(data) > MAX_BYTES:
                raise RuntimeError(f"{path}: answer too large")
            return data, answer.headers

    def manifest(self, reference):
        """(content, type, digest). The digest is calculated here, not taken from the answer."""
        data, headers = self.call("GET", f"/v2/{self.repo}/manifests/{reference}")
        digest = "sha256:" + hashlib.sha256(data).hexdigest()
        if reference.startswith("sha256:") and digest != reference:
            raise RuntimeError(f"{reference} has other content")
        return data, headers.get_content_type(), digest

    def tags(self):
        """Every name, over all pages of the answer. A repo without an image has none."""
        found, path = [], f"/v2/{self.repo}/tags/list?n=100"
        while path:
            try:
                data, headers = self.call("GET", path)
            except urllib.error.HTTPError as error:
                if error.code == 404:
                    return []
                raise
            found += json.loads(data).get("tags") or []
            following = re.match(r"<([^>]+)>", headers.get("Link", ""))
            path = following[1].removeprefix(self.base) if following else None
        return found

    def present(self):
        return {name: self.manifest(name)[2] for name in self.tags() if re.fullmatch(r"\d+(\.\d+){0,2}", name)}

    def put(self, name, digest):
        data, kind, _ = self.manifest(digest)
        self.call("PUT", f"/v2/{self.repo}/manifests/{name}", data, kind)
        if self.manifest(name)[2] != digest:
            raise RuntimeError(f"{name} does not point to {digest}")


def images(name, digest):
    registry = Registry(name)
    for entry in json.loads(registry.manifest(digest)[0])["manifests"]:
        image = json.loads(registry.manifest(entry["digest"])[0])
        print(entry["platform"]["architecture"], entry["digest"], image["config"]["digest"])


def names(name, version, digest):
    registry = Registry(name)
    todo, overtaken, latest = changes(version, digest, registry.present())
    for short, target in todo:
        registry.put(short, target)
        print(f"{short} -> {target}", file=sys.stderr)
        if os.environ.get("STOP_AFTER") == short:         # only for the test of an interrupted run
            sys.exit(3)
    print(f"overtaken={str(overtaken).lower()}\nlatest={str(latest).lower()}")


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "images":
        images(*sys.argv[2:])
    elif len(sys.argv) == 4 and sys.argv[1] == "digest":
        print(Registry(sys.argv[2]).manifest(sys.argv[3])[2])
    elif len(sys.argv) == 5 and sys.argv[1] == "names" and re.fullmatch(r"\d+\.\d+\.\d+", sys.argv[3]):
        names(*sys.argv[2:])
    else:
        sys.exit(__doc__)
