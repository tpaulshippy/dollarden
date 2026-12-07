#!/usr/bin/env python3
"""Dispatch an Xcode Cloud build run via the App Store Connect API.

No third-party GitHub Actions required — same JWT approach as the portal
helper scripts, dependency-free apart from PyJWT (`pip install 'pyjwt[crypto]'`).

Env:
  ASC_ISSUER_ID, ASC_KEY_ID, ASC_PRIVATE_KEY  — Team Key with API access.
  XCODE_CLOUD_WORKFLOW_ID                    — target workflow UUID.
  GIT_BRANCH_NAME                              — branch to build (e.g. master).

Appends `build-number` and `build-id` to $GITHUB_OUTPUT when present.
"""

import json
import os
import sys
import time
import urllib.error
import urllib.request

import jwt

BASE = "https://api.appstoreconnect.apple.com"


def api(token, method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        BASE + path,
        data=data,
        method=method,
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(req) as r:
            return json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        sys.exit(f"API {method} {path} failed: {e.code} {e.read()[:500]!r}")


def main():
    issuer = os.environ["ASC_ISSUER_ID"]
    key_id = os.environ["ASC_KEY_ID"]
    private_key = os.environ["ASC_PRIVATE_KEY"]
    workflow_id = os.environ["XCODE_CLOUD_WORKFLOW_ID"]
    branch = os.environ["GIT_BRANCH_NAME"]

    now = int(time.time())
    token = jwt.encode(
        {
            "iss": issuer,
            "iat": now,
            "exp": now + 15 * 60,
            "aud": "appstoreconnect-v1",
        },
        private_key,
        algorithm="ES256",
        headers={"kid": key_id},
    )

    repo_id = api(token, "GET", f"/v1/ciWorkflows/{workflow_id}/repository")["data"][
        "id"
    ]
    want = f"refs/heads/{branch}"
    ref_id = None
    url = f"/v1/scmRepositories/{repo_id}/gitReferences?limit=200"
    while url and ref_id is None:
        page = api(token, "GET", url)
        for r in page.get("data", []):
            if r["attributes"].get("canonicalName") == want:
                ref_id = r["id"]
                break
        url = page.get("links", {}).get("next", "").replace(BASE, "")
    if ref_id is None:
        sys.exit(f"No live git reference {want} on the connected repository.")
    run = api(
        token,
        "POST",
        "/v1/ciBuildRuns",
        {
            "data": {
                "type": "ciBuildRuns",
                "relationships": {
                    "workflow": {
                        "data": {"type": "ciWorkflows", "id": workflow_id}
                    },
                    "sourceBranchOrTag": {
                        "data": {"type": "scmGitReferences", "id": ref_id}
                    },
                },
            }
        },
    )
    attrs = run["data"]["attributes"]
    print(f"Dispatched build run {attrs['number']} ({run['data']['id']}).")
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a") as f:
            f.write(f"build-number={attrs['number']}\nbuild-id={run['data']['id']}\n")


if __name__ == "__main__":
    main()
