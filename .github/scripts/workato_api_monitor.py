#!/usr/bin/env python3
"""Detect Workato API documentation/schema changes and open GitHub issues.

The monitor deliberately stores hashes, not API responses. This keeps the
public repository from becoming a copy of a potentially private Workato API
collection. A hidden state comment in one open issue is used as the baseline.
"""

from __future__ import annotations

import hashlib
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from typing import Any


STATE_MARKER = "<!-- workato-api-monitor-state -->"
CHANGE_MARKER = "<!-- workato-api-monitor-change -->"
GITHUB_API_VERSION = "2022-11-28"
MAX_RESPONSE_BYTES = 20 * 1024 * 1024


def required_env(name: str) -> str:
    value = os.environ.get(name, "").strip()
    if not value:
        raise RuntimeError(f"Required environment variable is missing: {name}")
    return value


def sha256(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def fetch(url: str, token: str | None = None) -> bytes:
    headers = {
        "Accept": "application/json, text/markdown;q=0.9, */*;q=0.1",
        "User-Agent": "workato-ops-mcp-api-monitor",
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"

    request = urllib.request.Request(url, headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            body = response.read(MAX_RESPONSE_BYTES + 1)
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"Workato source returned HTTP {exc.code}: {url}") from None
    except urllib.error.URLError as exc:
        raise RuntimeError(f"Workato source could not be fetched: {url}") from exc

    if len(body) > MAX_RESPONSE_BYTES:
        raise RuntimeError(f"Workato source is larger than {MAX_RESPONSE_BYTES} bytes: {url}")
    return body


def canonical_document(body: bytes, content_type: str) -> bytes:
    if content_type == "json":
        try:
            parsed = json.loads(body.decode("utf-8-sig"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise RuntimeError("Workato OpenAPI response was not valid JSON") from exc
        return json.dumps(
            parsed,
            ensure_ascii=False,
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")

    return body.decode("utf-8-sig").replace("\r\n", "\n").strip().encode("utf-8")


def github_request(method: str, path: str, token: str, payload: dict[str, Any] | None = None) -> Any:
    api_url = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
    data = None
    headers = {
        "Accept": "application/vnd.github+json",
        "Authorization": f"Bearer {token}",
        "User-Agent": "workato-ops-mcp-api-monitor",
        "X-GitHub-Api-Version": GITHUB_API_VERSION,
    }
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"

    request = urllib.request.Request(
        f"{api_url}{path}",
        data=data,
        headers=headers,
        method=method,
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            response_body = response.read()
    except urllib.error.HTTPError as exc:
        detail = exc.read(500).decode("utf-8", errors="replace")
        raise RuntimeError(f"GitHub API returned HTTP {exc.code}: {detail}") from None
    except urllib.error.URLError as exc:
        raise RuntimeError("GitHub API could not be reached") from exc

    if not response_body:
        return None
    return json.loads(response_body.decode("utf-8"))


def repository() -> str:
    return required_env("GITHUB_REPOSITORY")


def list_open_issues(token: str) -> list[dict[str, Any]]:
    query = urllib.parse.urlencode({"state": "open", "per_page": "100"})
    result = github_request("GET", f"/repos/{repository()}/issues?{query}", token)
    return [item for item in result if "pull_request" not in item]


def state_from_issue(issue: dict[str, Any]) -> dict[str, Any] | None:
    body = issue.get("body") or ""
    if STATE_MARKER not in body:
        return None
    encoded = body.split(STATE_MARKER, 1)[1].split("<!--", 1)[0].strip()
    try:
        state = json.loads(encoded)
    except json.JSONDecodeError:
        return None
    return state if isinstance(state, dict) else None


def state_body(state: dict[str, Any]) -> str:
    return f"{STATE_MARKER}\n{json.dumps(state, ensure_ascii=False, sort_keys=True)}\n<!-- /workato-api-monitor-state -->"


def ensure_state_issue(issues: list[dict[str, Any]]) -> tuple[dict[str, Any] | None, dict[str, Any] | None]:
    for issue in issues:
        state = state_from_issue(issue)
        if state is not None:
            return issue, state
    return None, None


def changed_sources(previous: dict[str, Any], current: dict[str, Any]) -> list[str]:
    old_sources = previous.get("sources", {})
    new_sources = current.get("sources", {})
    names = sorted(set(old_sources) | set(new_sources))
    return [name for name in names if old_sources.get(name) != new_sources.get(name)]


def change_issue_body(previous: dict[str, Any], current: dict[str, Any], sources: list[str]) -> str:
    run_url = os.environ.get("GITHUB_SERVER_URL", "https://github.com").rstrip("/")
    run_id = os.environ.get("GITHUB_RUN_ID", "local")
    lines = [
        CHANGE_MARKER,
        "## Workato API change detected",
        "",
        "The scheduled monitor detected a change in the configured Workato API sources.",
        "",
        "Changed sources:",
        *[f"- `{source}`" for source in sources],
        "",
        "Only SHA-256 fingerprints are included; API responses and tokens are not stored in this issue.",
        "",
        f"Workflow run: {run_url}/{repository()}/actions/runs/{run_id}",
        "",
        "Previous fingerprints:",
        "```json",
        json.dumps(previous.get("sources", {}), indent=2, sort_keys=True),
        "```",
        "Current fingerprints:",
        "```json",
        json.dumps(current.get("sources", {}), indent=2, sort_keys=True),
        "```",
    ]
    return "\n".join(lines)


def main() -> int:
    workato_token = required_env("WORKATO_API_TOKEN")
    github_token = required_env("GITHUB_TOKEN")
    base_url = os.environ.get("WORKATO_API_BASE_URL", "https://app.trial.workato.com/api").rstrip("/")
    collection_id = os.environ.get("WORKATO_API_COLLECTION_ID", "5050").strip()

    docs = canonical_document(
        fetch("https://docs.workato.com/en/workato-api.md"),
        "text",
    )
    resources = canonical_document(
        fetch("https://docs.workato.com/en/workato-api/resources.md"),
        "text",
    )
    openapi = canonical_document(
        fetch(f"{base_url}/api_collections/{urllib.parse.quote(collection_id)}/openapi", workato_token),
        "json",
    )

    now = datetime.now(timezone.utc).replace(microsecond=0).isoformat()
    current = {
        "version": 1,
        "checked_at": now,
        "collection_id": collection_id,
        "sources": {
            "developer_api_docs": sha256(docs),
            "developer_api_resources": sha256(resources),
            "api_collection_openapi": sha256(openapi),
        },
    }

    issues = list_open_issues(github_token)
    state_issue, previous = ensure_state_issue(issues)

    if state_issue is None or previous is None:
        created = github_request(
            "POST",
            f"/repos/{repository()}/issues",
            github_token,
            {
                "title": "[monitor-state] Workato API monitor baseline",
                "body": state_body(current),
            },
        )
        print(f"Initialized Workato API monitor baseline in issue #{created['number']}.")
        return 0

    sources = changed_sources(previous, current)
    if not sources:
        print("No Workato API changes detected.")
        return 0

    fingerprint = sha256(json.dumps(current["sources"], sort_keys=True).encode("utf-8"))
    duplicate_marker = f"Current fingerprint: `{fingerprint}`"
    duplicate = any(
        CHANGE_MARKER in (issue.get("body") or "") and duplicate_marker in (issue.get("body") or "")
        for issue in issues
    )
    body = change_issue_body(previous, current, sources) + f"\n\nCurrent fingerprint: `{fingerprint}`\n"
    if duplicate:
        print("The current Workato API change already has an open issue.")
    else:
        created = github_request(
            "POST",
            f"/repos/{repository()}/issues",
            github_token,
            {
                "title": "[Workato API change] Documentation or OpenAPI changed",
                "body": body,
            },
        )
        print(f"Created Workato API change issue #{created['number']}.")

    github_request(
        "PATCH",
        f"/repos/{repository()}/issues/{state_issue['number']}",
        github_token,
        {"body": state_body(current)},
    )
    print(f"Updated monitor baseline issue #{state_issue['number']}.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except RuntimeError as exc:
        print(f"::error::{exc}", file=sys.stderr)
        raise SystemExit(1)
