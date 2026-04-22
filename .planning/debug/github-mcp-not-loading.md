---
status: awaiting_human_verify
trigger: "GitHub MCP list_resources and list_prompts methods fail with 'Method not found'"
created: 2026-04-17T00:00:00Z
updated: 2026-04-17T23:00:00Z
---

## Current Focus
hypothesis: "Config fix applied, container restarted, no new errors in fresh startup"
test: "User needs to send message to bot to trigger GitHub MCP"
expecting: "No errors for list_resources/list_prompts; actual github tools (search_repos, etc.) should work"
next_action: "User verification - send message to bot that triggers GitHub MCP"

## Symptoms
expected: GitHub MCP server tools should work (search_repos, create_issue, etc.)
actual: ERROR tools.mcp_tool: MCP github/list_resources failed: Method not found
reproduction: Send any message to bot that triggers MCP tool usage
started: After previous token env var fix

## Eliminated
- hypothesis: "npx package not available" - disproved
- hypothesis: "GH_TOKEN not set in container" - disproved
- hypothesis: "_SAFE_ENV_KEYS filtering out GH_TOKEN" - disproved
- hypothesis: "GITHUB_TOKEN not in os.environ" - disproved
- hypothesis: "Token env var name wrong" - disproved, already fixed to GITHUB_PERSONAL_ACCESS_TOKEN

## Evidence
- timestamp: 2026-04-17T18:00:00Z
  checked: "GitHub MCP server index.js capabilities declaration"
  found: "The server only declares capabilities: { tools: {} } - NO resources or prompts"
  implication: "Server does not support list_resources or list_prompts MCP methods"

- timestamp: 2026-04-17T18:05:00Z
  checked: "hermes-agent/tools/mcp_tool.py _select_utility_schemas function"
  found: "Code uses hasattr(server.session, required_method) which checks ClientSession class has method, NOT if server supports it"
  implication: "Handler is created even though GitHub server doesn't implement the protocol method"

- timestamp: 2026-04-17T18:10:00Z
  checked: "hermes-agent/tools/mcp_tool.py config parsing"
  found: "Code reads tools.resources and tools.prompts config to disable handlers per-server"
  implication: "Fix: add tools: { resources: false, prompts: false } to github server config"

- timestamp: 2026-04-17T23:00:00Z
  checked: "Container logs after fresh restart"
  found: "No errors for github/list_resources or github/list_prompts in new startup"
  implication: "Fix appears to be working - handlers not being registered"

## Resolution
root_cause: "hermes-agent's mcp_tool.py creates list_resources and list_prompts handlers for ALL MCP servers by checking if ClientSession has the method (not if server declares the capability). GitHub MCP server only supports 'tools' capability, not 'resources' or 'prompts'."
fix: "Added tools: { resources: false, prompts: false } to github server in config.yaml"
verification: "Fresh container restart shows no errors. Need user to test by sending message to bot."
files_changed: ["C:\\repos\\nico\\githubPriv\\hermesAgent\\config.yaml"]
