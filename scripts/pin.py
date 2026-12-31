"""Resolve reviewed workload tags and update matching local/production pins."""

import argparse
import json
from pathlib import Path
import re
import subprocess

DEPLOYMENTS = Path(__file__).resolve().parents[1] / "deployments"
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def read_workload(app, version):
    require(re.fullmatch(r"[a-z][a-z0-9-]{0,22}", app), "Invalid application name")
    documents = {}
    for env in ("production", "test"):
        data = json.loads((DEPLOYMENTS / f"{env}.json").read_text())
        require(data["environment"] == env and data["region"] == "us-east-2", "Unexpected inventory")
        require(app in data["workloads"], f"Unknown {env} workload")
        documents[env] = data

    prod = documents["production"]
    pin = prod["workloads"][app]
    require(pin == documents["test"]["workloads"][app], "Reconcile inventory drift before updating")
    require(pin["platform"] == "linux/amd64" and DIGEST.fullmatch(pin["digest"]), "Invalid current pin")
    repo = pin["repository"]
    ecr = re.fullmatch(r"([0-9]{12})\.dkr\.ecr\.us-east-2\.amazonaws\.com/lucidity/apps/" + app, repo)
    if ecr:
        require(app in prod["ecr_apps"], "ECR publisher is not configured")
        require(re.fullmatch(r"[a-f0-9]{40}", version), "Use the app's full main commit SHA")
    else:
        require(re.fullmatch(r"(ghcr\.io|docker\.io)/[a-z0-9][a-z0-9._-]*/[a-z0-9][a-z0-9._-]*", repo),
                "Unsupported public registry or repository")
        require(re.fullmatch(r"v?[0-9]+\.[0-9]+\.[0-9]+", version), "Use an exact release tag")
    return documents, ecr[1] if ecr else "public"


def query(*args):
    return json.loads(subprocess.check_output(args, timeout=90))


def resolve(pin, version, registry):
    repo = pin["repository"]
    if registry != "public":
        name = repo.split("/", 1)[1]
        data = query("aws", "ecr", "describe-images", "--region", "us-east-2",
                     "--registry-id", registry, "--repository-name", name,
                     "--image-ids", "imageTag=" + version, "--output", "json")
        image, = data["imageDetails"]
        require(image["registryId"] == registry and image["repositoryName"] == name
                and version in image["imageTags"], "Unexpected ECR image")
        digest = image["imageDigest"]
    else:
        inspect = ("docker", "buildx", "imagetools", "inspect", "--format")
        result = query(*inspect, "{{json .Manifest}}", f"{repo}:{version}")
        digest = result["digest"]
        require(DIGEST.fullmatch(digest), "Invalid registry digest")
        if "manifests" in result:
            matches = [m["digest"] for m in result["manifests"]
                       if m.get("platform", {}).get("os") == "linux"
                       and m.get("platform", {}).get("architecture") == "amd64"]
            require(len(matches) == 1 and DIGEST.fullmatch(matches[0]), "Expected one linux/amd64 image")
            # Preserve older single-platform pins when refreshing the same release.
            if pin["digest"] == matches[0]:
                digest = matches[0]
        else:
            image = query(*inspect, "{{json .Image}}", f"{repo}${digest}")
            require(image["os"] == "linux" and image["architecture"] == "amd64", "Wrong image platform")
    require(DIGEST.fullmatch(digest), "Invalid image digest")
    return digest


def update(action, app, version, expected=""):
    docs, registry = read_workload(app, version)
    if action == "registry":
        return registry
    if expected:
        require(DIGEST.fullmatch(expected), "Invalid expected digest")
    pin = docs["production"]["workloads"][app]
    if action == "resolve":
        digest = resolve(pin, version, registry)
        require(not expected or expected == digest, "Published digest does not match the registry")
        return digest

    # The writer runs on a separate runner at the same trusted main revision.
    require(action == "write" and expected, "Missing verified digest")
    require(pin["version"] != version or pin["digest"] == expected,
            "Refusing an upstream replacement of an existing version")
    for env, doc in docs.items():
        doc["workloads"][app].update(version=version, digest=expected)
        (DEPLOYMENTS / f"{env}.json").write_text(json.dumps(doc, indent=2) + "\n")
    return expected


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["registry", "resolve", "write"])
    parser.add_argument("app")
    parser.add_argument("version")
    parser.add_argument("expected", nargs="?", default="")
    args = parser.parse_args()
    print(update(args.action, args.app, args.version, args.expected))
