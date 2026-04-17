#!/bin/bash
# Simple web search using DuckDuckGo HTML (no API key required)
# Usage: ./ddg_search.sh "search query"

QUERY="$1"
if [ -z "$QUERY" ]; then
    echo "Usage: $0 <search query>"
    exit 1
fi

# URL encode the query
ENCODED_QUERY=$(echo "$QUERY" | python3 -c "import sys, urllib.parse; print(urllib.parse.quote(sys.stdin.read().strip()))")

# Fetch DuckDuckGo HTML results
curl -s "https://html.duckduckgo.com/html/?q=${ENCODED_QUERY}" | \
    grep -oP '(?<=<a class="result__snippet" href=")[^"]*' | \
    head -10