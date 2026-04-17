#!/usr/bin/env python3
"""
Free Web Search using DuckDuckGo Instant Answer API
No API key required

Usage: python3 ddg_search.py "search query"
"""

import json
import sys
import urllib.request
import urllib.parse

DDG_API = "https://api.duckduckgo.com/"

def search(query: str) -> str:
    """Search using DuckDuckGo Instant Answer API (free, no key)"""
    try:
        params = urllib.parse.urlencode({
            "q": query,
            "format": "json",
            "no_html": 1,
            "skip_disambig": 1
        })
        url = f"{DDG_API}?{params}"

        req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
        with urllib.request.urlopen(req, timeout=10) as response:
            data = json.loads(response.read().decode())

        results = []
        # Add Related Topics
        if "RelatedTopics" in data:
            for topic in data["RelatedTopics"][:10]:
                if "Text" in topic and "FirstURL" in topic:
                    results.append(f"- {topic['Text']}\n  {topic['FirstURL']}")

        # Add Abstract if available
        if data.get("AbstractText"):
            results.insert(0, f"**{data.get('AbstractTitle', 'Overview')}**\n{data['AbstractText']}\n{data.get('AbstractURL', '')}")

        # Add Answer
        if data.get("Answer"):
            results.insert(0, f"**Answer:** {data['Answer']}")

        return "\n\n".join(results) if results else "No results found"

    except Exception as e:
        return f"Search error: {str(e)}"

if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage: python3 ddg_search.py <search query>")
        sys.exit(1)

    query = " ".join(sys.argv[1:])
    print(search(query))