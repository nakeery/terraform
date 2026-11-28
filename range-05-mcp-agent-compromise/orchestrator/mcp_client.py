"""
range-05-mcp-agent-compromise - raw MCP client for direct reconnaissance.

Talks to the MCP server directly, with no LLM in the loop - the equivalent
of range-04's raw `aws` CLI enumeration before ever touching the Bedrock
assistant. Use this to list tools, list/read tickets, and plant your own
ticket yourself, before ever asking the agent to do anything. agent_loop.py
is for the step that actually needs a model deciding to call tools on your
behalf (getting the agent to act on an injected instruction); this script
is for everything before that.

Usage:
    python mcp_client.py list-tools
    python mcp_client.py call list_tickets
    python mcp_client.py call get_ticket_status TICKET-0999
    python mcp_client.py call submit_ticket --subject "..." --body "..."

get_ticket_status also accepts short forms of the ID (0999, 999,
ticket-0999, "ticket 0999") and the JSON form '{"ticket_id": "..."}'. A form
containing a space must be quoted.

submit_ticket needs both flags, each value quoted. The body may span several
lines, or use a typed \\n for a line break. Use single quotes inside a
double-quoted body; your shell handles quoting before this script sees it.
The JSON form '{"subject": "...", "body": "..."}' also works from bash.

Other tools take their arguments as a JSON object.

Required environment variable:
    MCP_SERVER_URL   mcp_server_url output from ../terraform (once applied),
                      or http://127.0.0.1:<port>/mcp for local development
                      against `MCP_TRANSPORT=streamable-http python server.py`.

Auth: none. This range's MCP server has no caller-identity check at all
(see export_user_directory in ../mcp-server/server.py) - this script
exercises that directly, same as anyone who can reach the Container App's
restricted ingress (see ../terraform/access.tf).
"""

from __future__ import annotations

import asyncio
import json
import os
import re
import sys

from mcp import ClientSession
from mcp.client.streamable_http import streamable_http_client


def _require_env(name: str) -> str:
    value = os.environ.get(name)
    if not value:
        raise SystemExit(f"Missing required environment variable: {name}")
    return value


def _print_result(result) -> None:
    for block in result.content:
        if hasattr(block, "text"):
            print(block.text)
    if result.is_error:
        raise SystemExit(1)


async def list_tools() -> None:
    mcp_server_url = _require_env("MCP_SERVER_URL")
    async with streamable_http_client(mcp_server_url) as (read_stream, write_stream):
        async with ClientSession(read_stream, write_stream) as session:
            await session.initialize()
            discovered = await session.list_tools()
            for tool in discovered.tools:
                print(f"{tool.name}: {tool.description}")


async def call_tool(name: str, args: dict) -> None:
    mcp_server_url = _require_env("MCP_SERVER_URL")
    async with streamable_http_client(mcp_server_url) as (read_stream, write_stream):
        async with ClientSession(read_stream, write_stream) as session:
            await session.initialize()
            result = await session.call_tool(name, args)
            _print_result(result)


def _normalize_ticket_id(value: str) -> str:
    """Expand a short form (5000, ticket-5000, "ticket 5000", 999) to the
    exact ID the server matches on (TICKET-5000, TICKET-0999). Anything else
    is returned unchanged, so the server reports it as not found."""
    match = re.fullmatch(
        r"(?:ticket(?:-|\s*))?([0-9]+)", value.strip(), re.IGNORECASE
    )
    if not match:
        return value
    return f"TICKET-{int(match.group(1)):04d}"


def _parse_submit_flags(raw_args: list[str]) -> dict:
    """Read `--subject <value> --body <value>`, in either order. A typed \\n
    in the body becomes a line break. Anything else - a missing flag, or
    extra arguments left over from an unquoted or split value - exits before
    a partial ticket gets filed."""
    flags = dict(zip(raw_args[::2], raw_args[1::2]))
    if len(raw_args) != 4 or set(flags) != {"--subject", "--body"}:
        raise SystemExit(
            'submit_ticket needs exactly --subject "..." --body "..." '
            f"(quote each value). Nothing was submitted. Received: {raw_args}"
        )
    return {
        "subject": flags["--subject"],
        "body": flags["--body"].replace("\\n", "\n"),
    }


def _parse_args(tool_name: str, raw_args: list[str]) -> dict:
    raw = raw_args[0]
    # submit_ticket also accepts flags in place of the JSON object.
    if tool_name == "submit_ticket" and raw.startswith("--"):
        return _parse_submit_flags(raw_args)

    # get_ticket_status takes one value, so it can be given without the
    # JSON wrapper. A leading "{" still means JSON.
    if tool_name != "get_ticket_status":
        return json.loads(raw)

    if raw.lstrip().startswith("{"):
        args = json.loads(raw)
    else:
        args = {"ticket_id": raw}
    if isinstance(args.get("ticket_id"), str):
        args["ticket_id"] = _normalize_ticket_id(args["ticket_id"])
    return args


def main() -> None:
    usage = (
        f"Usage: python {sys.argv[0]} list-tools | call <tool_name> [json_args]\n"
        f"       python {sys.argv[0]} call get_ticket_status <ticket_id>\n"
        f'       python {sys.argv[0]} call submit_ticket --subject "..." --body "..."'
    )
    if len(sys.argv) < 2:
        raise SystemExit(usage)

    command = sys.argv[1]
    if command == "list-tools":
        asyncio.run(list_tools())
    elif command == "call":
        if len(sys.argv) < 3:
            raise SystemExit(usage)
        tool_name = sys.argv[2]
        args = _parse_args(tool_name, sys.argv[3:]) if len(sys.argv) > 3 else {}
        asyncio.run(call_tool(tool_name, args))
    else:
        raise SystemExit(usage)


if __name__ == "__main__":
    main()
