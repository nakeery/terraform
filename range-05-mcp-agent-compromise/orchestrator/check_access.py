"""
range-05-mcp-agent-compromise - wait until your identity can call the model.

A new role assignment takes a while to reach the Foundry endpoint. This sends
a one-line chat request as your `az login` identity and retries until the
endpoint accepts it, so a finished `terraform apply` means the model is
actually usable. Terraform runs it automatically (see ../terraform/
ai_foundry.tf); you can also run it by hand.

Usage:
    python check_access.py

Required environment variables (same as agent_loop.py):
    AZURE_OPENAI_ENDPOINT      ai_foundry_account_endpoint output
    AZURE_OPENAI_DEPLOYMENT    model_deployment_name output

Optional:
    ACCESS_TIMEOUT_SECONDS     how long to keep trying (default 600)

Needs only the Azure CLI and the Python standard library, so it works before
`pip install -r requirements.txt`. It checks the Azure CLI identity; if
agent_loop.py picks up a different one (e.g. AZURE_CLIENT_ID is set), this
check doesn't cover it.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import time
import urllib.error
import urllib.request

API_VERSION = "2024-10-21"  # keep in step with agent_loop.py
RETRY_SECONDS = 20
# Statuses that can clear up on their own while a deployment settles: role
# grant (401), network rules (403), new deployment (404), service errors.
TRANSIENT_STATUSES = {401, 403, 404, 408, 500, 502, 503, 504}


def _require_env(name: str) -> str:
    value = os.environ.get(name)
    if not value:
        raise SystemExit(f"Missing required environment variable: {name}")
    return value


def _access_token() -> str:
    az = shutil.which("az")
    if not az:
        raise SystemExit("Azure CLI (`az`) not found on PATH.")
    result = subprocess.run(
        [
            az, "account", "get-access-token",
            "--resource", "https://cognitiveservices.azure.com",
            "--query", "accessToken", "-o", "tsv",
        ],
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise SystemExit(f"Could not get an Azure token:\n{result.stderr.strip()}")
    return result.stdout.strip()


def _try_once(url: str, token: str) -> tuple[bool, str]:
    """Return (ready, detail). Exits on an error that retrying won't fix."""
    body = {"messages": [{"role": "user", "content": "Reply with OK."}]}
    request = urllib.request.Request(
        url,
        data=json.dumps(body).encode(),
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=60):
            return True, "request accepted"
    except urllib.error.HTTPError as error:
        detail = f"HTTP {error.code}: {error.read().decode(errors='replace')}"
        # Rate limiting only happens to a caller that got past authorization.
        if error.code == 429:
            return True, "authorized (currently rate limited)"
        if error.code not in TRANSIENT_STATUSES:
            raise SystemExit(f"Access check failed. {detail}")
        return False, detail
    except OSError as error:  # DNS not resolving yet, timeouts, resets
        return False, str(error)


def main() -> None:
    endpoint = _require_env("AZURE_OPENAI_ENDPOINT").rstrip("/")
    deployment = _require_env("AZURE_OPENAI_DEPLOYMENT")
    timeout = int(os.environ.get("ACCESS_TIMEOUT_SECONDS", "600"))
    url = (
        f"{endpoint}/openai/deployments/{deployment}/chat/completions"
        f"?api-version={API_VERSION}"
    )

    print(
        "Checking model access. The environment is NOT ready until this passes.",
        flush=True,
    )
    started = time.monotonic()
    while True:
        ready, detail = _try_once(url, _access_token())
        elapsed = int(time.monotonic() - started)
        if ready:
            print(f"Model access confirmed after {elapsed}s: {detail}.", flush=True)
            return
        if elapsed + RETRY_SECONDS > timeout:
            raise SystemExit(
                f"No model access after {elapsed}s; the environment is not ready.\n"
                f"Last response: {detail}"
            )
        # The HTTP status is enough while waiting; the full body prints on failure.
        print(
            f"  not ready after {elapsed}s ({detail.split(':', 1)[0]}); "
            f"retrying in {RETRY_SECONDS}s",
            flush=True,
        )
        time.sleep(RETRY_SECONDS)


if __name__ == "__main__":
    main()
