#!/usr/bin/env python3
"""
Free Web Search MCP Server using SearXNG (open source meta-search engine)
No API key required - uses public SearXNG instances or self-hosted

Available tools:
- search: Web search using SearXNG
- get_result: Fetch specific URL content

Configuration:
- SEARXNG_URL: Base URL of SearXNG instance (default: https://search.alexbevi.com)
"""

import json
import os
import sys
import urllib.request
import urllib.parse
from typing import Any

try:
    from mcp.server.fastmcp import FastMCP
except ImportError:
    print("Installing mcp...")
    import subprocess
    subprocess.check_call([sys.executable, "-m", "pip", "install", "mcp"])
    from mcp.server.fastmcp import FastMCP

mcp = FastMCP("free-search")

SEARXNG_URL = os.environ.get("SEARXNG_URL", "https://search.alexbevi.com")
HEADERS = {"User-Agent": "HermesAgent/1.0"}

@mcp.tool()
def search(query: str, limit: int = 10) -> str:
    """Search the web using SearXNG (free, no API key required)"""
    try:
        params = urllib.parse.urlencode({
            "q": query,
            "format": "json",
            "engines": "duckduckgo,google,wikipedia",
            "limit": limit
        })
        url = f"{SEARXNG_URL}/search?{params}"

        req = urllib.request.Request(url, headers=HEADERS)
        with urllib.request.urlopen(req, timeout=15) as response:
            results = json.loads(response.read().decode())

        if "results" in results:
            output = []
            for i, r in enumerate(results["results"][:limit], 1):
                title = r.get("title", "No title")
                url = r.get("url", "")
                content = r.get("content", "")[:200]
                output.append(f"{i}. {title}\n   {url}\n   {content[:150]}...")
            return "\n\n".join(output) if output else "No results found"
        elif "hits" in results:
            # Alternative format
            output = []
            for r in results["hits"].get("google", [])[:limit]:
                title = r.get("title", "No title")
                url = r.get("url", "")
                desc = r.get("desc", "")
                output.append(f"- {title}\n  {url}\n  {desc}")
            return "\n\n".join(output) if output else "No results found"
        else:
            return f"No results. Raw: {str(results)[:500]}"
    except Exception as e:
        return f"Search error: {str(e)}"

@mcp.tool()
def fetch_url(url: str) -> str:
    """Fetch content from a specific URL"""
    try:
        req = urllib.request.Request(url, headers=HEADERS)
        with urllib.request.urlopen(req, timeout=10) as response:
            content = response.read().decode("utf-8", errors="ignore")
            # Trim to first 2000 chars
            return content[:2000] + "..." if len(content) > 2000 else content
    except Exception as e:
        return f"Fetch error: {str(e)}"

if __name__ == "__main__":
    mcp.run()