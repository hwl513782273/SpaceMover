#!/usr/bin/env python3
"""Idempotent GitHub release publisher (no `gh` CLI needed).

Reads the GitHub PAT from the TOKEN environment variable (never hard-coded).
- Creates the release if the tag is absent, else reuses it.
- Uploads each DMG, skipping assets that already exist (deletes+reuploads on --force).
- Optionally sets the repo description (About) and homepage.

Pure python stdlib; JSON built with json.dumps to avoid shell \\n escaping bugs.
"""
import os
import sys
import json
import argparse
import urllib.parse
import urllib.request
import urllib.error

API = "https://api.github.com"


def api_call(method, path, token, data=None, accept="application/vnd.github+json",
             content_type=None, raw_body=None):
    url = API + path
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": accept,
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "spacemover-publish",
    }
    if data is not None:
        raw_body = json.dumps(data).encode("utf-8")
        headers["Content-Type"] = content_type or "application/json"
    req = urllib.request.Request(url, data=raw_body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=120) as resp:
            return resp.getcode(), resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except Exception as e:  # noqa: BLE001
        return -1, str(e)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--repo", required=True, help="owner/REPO")
    p.add_argument("--tag", required=True)
    p.add_argument("--name", required=True)
    p.add_argument("--dmgs", nargs="+", required=True)
    p.add_argument("--notes", default="")
    p.add_argument("--commitish", default="main")
    p.add_argument("--description", default=None, help="repo About (Chinese)")
    p.add_argument("--homepage", default=None)
    p.add_argument("--force", action="store_true", help="reupload existing assets")
    args = p.parse_args()

    token = os.environ.get("TOKEN")
    if not token:
        sys.exit("ERROR: TOKEN env not set")
    repo = args.repo

    # 1) repo description (About) — Chinese, per publish rules
    if args.description or args.homepage:
        patch = {}
        if args.description:
            patch["description"] = args.description
        if args.homepage:
            patch["homepage"] = args.homepage
        code, body = api_call("PATCH", f"/repos/{repo}", token, data=patch)
        if code in (200, 201):
            print(f"[ok] repo About updated")
        else:
            print(f"[warn] set description failed {code}: {body[:200]}")

    # 2) get or create release
    code, body = api_call("GET", f"/repos/{repo}/releases/tags/{args.tag}", token)
    if code == 200:
        rel = json.loads(body)
        print(f"[ok] release exists id={rel['id']}")
    else:
        code, body = api_call("POST", f"/repos/{repo}/releases", token, data={
            "tag_name": args.tag,
            "name": args.name,
            "body": args.notes,
            "target_commitish": args.commitish,
            "draft": False,
            "prerelease": False,
        })
        if code not in (200, 201):
            sys.exit(f"ERROR: create release failed {code}: {body[:300]}")
        rel = json.loads(body)
        print(f"[ok] release created id={rel['id']}")

    upload_base = rel["upload_url"].rsplit("{", 1)[0]
    existing = {a["name"]: a["id"] for a in rel.get("assets", [])}

    # 3) upload each DMG (idempotent)
    for dmg in args.dmgs:
        name = os.path.basename(dmg)
        if name in existing:
            if not args.force:
                print(f"[skip] asset {name} already exists")
                continue
            # delete then reupload
            api_call("DELETE", f"/repos/{repo}/releases/assets/{existing[name]}", token)
            print(f"[ok] deleted old asset {name}")
        with open(dmg, "rb") as f:
            data = f.read()
        url = upload_base + "?" + urllib.parse.urlencode({"name": name})
        req = urllib.request.Request(url, data=data, method="POST", headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/octet-stream",
            "Accept": "application/vnd.github+json",
            "User-Agent": "spacemover-publish",
        })
        try:
            with urllib.request.urlopen(req, timeout=180) as resp:
                c = resp.getcode()
                rb = resp.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            c, rb = e.code, e.read().decode("utf-8", "replace")
        if c in (200, 201):
            print(f"[ok] uploaded {name} ({len(data)} bytes)")
        else:
            print(f"[ERROR] upload {name} failed {c}: {rb[:200]}")

    print(f"\n[done] {args.name}: https://github.com/{repo}/releases/tag/{args.tag}")


if __name__ == "__main__":
    main()
