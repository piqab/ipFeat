# ipFeat sing-box patch

This document is the source and behavior checklist for porting the local macOS sing-box patch. The base is sing-box `v1.14.4` at commit `c005f35300ce76427dc285481ec5695f5b179cd2`. [Patch revision 25](patches/sing-box-1.14.4-ipfeat-25.patch) is applied by [build-patched-sing-box.sh](scripts/build-patched-sing-box.sh). VPS installations use an official sing-box binary.

Revision 25 attributes commands launched through bundled helpers to the configured main application when both appear in the process ancestry. Revision 24 separates per-parent child routes from shared executable routes. When either scope has no rule, sing-box requests a route in that scope. Dismissing the request rejects the pending connection without saving a rule. Revision 22 checks exact IPv4 blocks first, then application blocks, before evaluating route prompts. The live rules give personal profiles precedence over group profiles and evaluate each IP profile before an application profile at the same level.

## Why the local patch exists

1. Apply app, group and saved process rules without restarting TUN or dropping existing connections.
2. Attribute a connection to its socket owner and verified parent chain. This lets a child such as `curl`, `ssh` or `git` inherit the relevant app's route.
3. Before a new IPv4 connection, ask ipFeat for a route when an app's child command has no saved choice. Private IPv4 prompting is optional.
4. Ask for a route for any unlisted app, command or background process on its first routed IPv4 connection. ipFeat exposes this policy option in sing-box settings. A saved route applies to later launches; a one-time choice applies only to the current launch. Each choice carries a separate local-network permission.
5. Use standard sing-box interface detection for direct local connections. The debug log records the interface selected by the dialer.
6. Persist IPv4 upload and download counters by actual outbound, day and verified process ancestry while ipFeat's window is closed.

IPv4 configuration generation, profiles, groups, local network access, WebKit handling and the user interface live in ipFeat.

## Complete source inventory

The patch changes these 33 sing-box source files. When porting, review each change against the target release; a successful textual apply is insufficient.

| File | Required change |
| --- | --- |
| `adapter/platform.go` | Add process start time and verified ancestor executable paths to `ConnectionOwner`. |
| `box.go` | Register the traffic tracker when `IPFEAT_TRAFFIC_PATH` is set, without opening a network API. |
| `cmd/sing-box/cmd.go` | Register the `--ipfeat-policy` CLI flag. |
| `cmd/sing-box/cmd_check.go` | Validate the policy alongside the base config in `sing-box check`. |
| `cmd/sing-box/cmd_run.go` | Load policy before starting, then watch its SHA-256 for live updates. |
| `cmd/sing-box/cmd_version.go` | Print the exact `ipFeat patch: 1.14.4-25` marker. |
| `common/dialer/default.go` | Install diagnostics on ordinary outbound sockets when debug logging is enabled. |
| `common/dialer/ipfeat_socket_trace_darwin.go` | Log the Darwin bound-interface index and socket setup errors with the flow ID. |
| `common/dialer/ipfeat_socket_trace_other.go` | Keep other platforms on the ordinary dialer. |
| `common/process/ancestor_darwin.go` | Read verified process identity and walk the Darwin parent chain. |
| `common/process/ancestor_darwin_test.go` | Test identity, UID, login bridge and ancestry. |
| `common/process/searcher_darwin_shared.go` | Verify socket owner identity before attributing the path; reject ambiguous UDP owners. |
| `common/trafficcontrol/ipfeat_stats.go` | Checkpoint byte deltas per IPv4 flow and day, persist atomic snapshots and restore them on engine restart. |
| `common/trafficcontrol/ipfeat_stats_test.go` | Test restart persistence, per-flow checkpointing and daily splits. |
| `common/trafficcontrol/manager.go` | Record final flow deltas and start the periodic statistics writer. |
| `option/rule.go` | Accept `ancestor_process_path_regex` in route rules. |
| `option/rule_set.go` | Accept the same condition in headless rule sets. |
| `route/ipfeat_live.go` | Validate and atomically replace live rules, compatibility switches, prompt metadata and known paths; invalidate removed saved decisions. |
| `route/ipfeat_prompt.go` | Prompt for attributed external IPv4 processes; optionally ask for unattributed external flows; apply a selected outbound to an unattributed flow; cache per-launch process decisions. |
| `route/ipfeat_prompt_test.go` | Test child, unknown and unattributed prompts, delayed replies and cache invalidation. |
| `route/network.go` | Log the interface selected by ordinary interface detection at debug level. |
| `route/process_cache.go` | Bypass stale Darwin process-owner cache while live policy is enabled. |
| `route/route.go` | Evaluate prompts and live rules. Reject unsupported TUN UDP early so clients can fall back to TCP on the same outbound. |
| `route/ipfeat_transport_test.go` | Test the TUN-only early rejection of unsupported UDP. |
| `route/router.go` | Hold atomic policy and synchronized prompt state; expose current rules. |
| `route/rule/rule_default.go` | Compile ancestor conditions in ordinary rules. |
| `route/rule/rule_headless.go` | Compile ancestor conditions in headless rules. |
| `route/rule/rule_item_process_path_regex.go` | Match regexes against the owner path or verified ancestor paths. |
| `route/rule/rule_item_process_path_regex_test.go` | Test owner and ancestor matching boundaries. |
| `route/rule/rule_set.go` | Classify ancestor conditions as process rules. |
| `route/rule/rule_set_local.go` | Synchronize reads and cleanup of local rule sets. |
| `route/rule_conds.go` | Classify ancestor conditions as process conditions. |

## Live policy

ipFeat writes `sing-box-base.json` and `sing-box-policy.json` under `~/Library/Application Support/ipFeat/`. The base contains TUN, DNS, inbounds, outbounds and stable rules. The policy contains rules that can change while sing-box runs:

```json
{
  "rules": [
    {"process_path_regex": ["^/Applications/Example\\.app/"], "action": "route", "outbound": "proxy"}
  ],
  "prompts": [
    {
      "application_id": "UUID",
      "application_name": "Example",
      "process_path_regex": ["^/Applications/Example\\.app/"],
      "exclude_process_paths": ["/usr/bin/ssh"]
    }
  ],
  "ask_unknown_processes": true,
  "prompt_local_connections": false,
  "control_unattributed_connections": false,
  "prompt_every_connection": false,
  "initial_prompt_required": true,
  "known_process_paths": ["/usr/bin/ssh", "/opt/homebrew/bin/brew"],
  "known_process_path_regex": ["^/Applications/Example\\.app/"],
  "socket_path": "/Users/USER/Library/Application Support/ipFeat/child-route.sock"
}
```

The engine starts with `run --ipfeat-policy PATH`; validation uses `check -c BASE --ipfeat-policy POLICY`. ipFeat atomically replaces the policy file. sing-box checks its SHA-256 every 250 ms and applies changed content after validating it. Invalid content leaves the previous table active and is logged; the watcher retries when the file content changes again. An absent or invalid policy at engine startup prevents startup. Existing TCP and UDP flows keep their selected outbound. Changing base outbounds, TUN or DNS still requires a service restart.

The policy accepts at most 2 MiB, 4,096 route rules, 256 prompt definitions, 4,096 known paths and 4,096 known path regexes. Live route rules must be self-contained ordinary or logical rules; rule-set references are rejected. Every route outbound must already exist in the base configuration. The live rules precede the base rules. `known_process_paths` includes permanent routes saved from prompts; `known_process_path_regex` includes configured apps. Known patterns match the socket owner and its verified ancestors. A child-specific prompt still takes precedence when the matching app enables child-command prompts; otherwise the child inherits that app's selected route without being intercepted by the unknown-process prompt. A child prompt's `exclude_process_paths` includes its saved child commands and permanent process routes.

Revision 9 removes the domain prompt exclusions. An unlisted process must receive a prompt even when its destination matches a global domain rule. The engine still evaluates non-final sniff actions before the prompt; the user's route choice then takes precedence for that process launch. Ordinary sing-box clients continue to use standard `domain` and `domain_suffix` route rules in exported client JSON.

`ancestor_process_path_regex` matches only verified parent executable paths. Ordinary `process_path_regex` matches the socket owner's executable. ipFeat combines these conditions to cover an app and its descendants.

## macOS process attribution

- Look up the TCP or UDP socket owner by source address and port. Ambiguous UDP ownership must never be assigned to an arbitrary PID.
- Verify PID, UID and process start time before and after reading the executable path. Do not reuse a stale owner cache while live policy is active.
- Walk at most 16 parent processes with the same identity checks. Stop if identity cannot be verified, a PID is reused, a parent starts after its child, or the chain crosses an unauthorized UID boundary.
- The iTerm2 chain may cross exactly one verified system `/usr/bin/login` process. `login` itself is not treated as the app. Do not inherit through `sudo` or another root process.
- When `proc_pidinfo(PROC_PIDTBSDINFO)` is unavailable for `login`, use `kern.proc.pid` with the same identity checks.

When attribution is uncertain, do not invent a process identity or parent. Local IPv4 destinations use direct routing without a prompt. When `control_unattributed_connections` is enabled, an external TUN IPv4 flow receives an unattributed, one-flow prompt; without an explicit answer it is blocked. Otherwise normal route evaluation continues. No permanent executable rule can be saved from an unattributed prompt. `ancestor_process_path_regex` is available in ordinary and headless rules, matches verified ancestor paths only, and never matches the socket owner's path. Live policy disables the long-lived process-owner cache on macOS, because source ports can be reused by another program.

## Route prompts

Process prompts require an external routed IPv4 destination. On the first external flow, `initial_prompt_required` opens the one-time setup panel before ordinary route evaluation. Its choices are written immediately to the live policy. `prompt_every_connection` then asks for every intercepted external IPv4 flow, regardless of whether the process is already listed; each flow has a unique request and decision. The sing-box and ipFeat processes are excluded to prevent recursive prompts. Outside that mode, child prompts, optional unknown-process prompts and optional unattributed prompts retain their targeted behavior.

When enabled, the unknown-process prompt covers external IPv4 flows from processes absent from known app and command paths. Local IPv4 flows bypass prompts and use `ipfeat-local-direct`, including DNS to a private resolver. Explicit block and local-only profiles retain their restrictions. **Save route** creates a permanent executable-path rule in ipFeat's saved-process group; it is included in encrypted backups and later launches do not prompt for that executable itself. **Use once** keeps the selected route for the current process instance. A transient choice is keyed by UID, PID, process start time and executable path. The parent path is included in the request to help identify helpers such as `git` launched by `brew`; the socket owner remains the actual process named in the prompt. The cache holds at most 1,024 entries; completed unknown entries are evicted oldest-first if it fills. Removing a saved route can prompt again on the next eligible connection from the same running process. Ordinary policy updates preserve unrelated unknown choices.

The engine sends one JSON line over a local Unix socket with `id`, `kind` (`setup`, `every`, `every_unattributed`, `child`, `unknown`, `local`, `local_unattributed` or `unattributed`), `application_id`, `application_name`, `command_path`, `destination` and optional `parent_path`. Requests wait for a visible answer and are queued by the app, although the requesting application may time out. The reply contains the same `id`, `allow_local_network`, and either an existing outbound tag, `reject`, or `use_default: true` for the ordinary policy. The engine checks socket and peer ownership. A missing socket, invalid peer, malformed reply or full queue is logged, and affected connections proceed under the existing route policy. Explicit reject replies still block the connection. The app watches these failures and displays an error. After ipFeat saves a choice, it returns that decision to the current and queued matching requests. The engine reloads the stored rules separately. Every-connection choices are removed after one flow, so no later connection can reuse the decision.

ipFeat generates rules in this order: IPv6 rejection, updater rule, domain sniffing, app redirects, local allowances and explicit app restrictions, global domain routes, saved child command choice, saved process route, app/group route, then default route. The prompt is evaluated after non-final sniff actions and before the first ordinary final rule, including a matching global domain route. The relevant patch files are `route/ipfeat_prompt.go`, `route/ipfeat_live.go` and `route/route.go`.

The `ipfeat-local-direct` outbound uses standard sing-box interface detection. The saved app and group policy does not pin an interface or subnet. The debug log records the interface chosen before a dial attempt.

ipFeat owns the corresponding configuration and UI in `RoutingModels.swift`, `RoutingStore.swift`, `SingBoxConfiguration.swift`, `ChildRoutePromptServer.swift` and `RoutePromptPanel.swift`. The Go patch does not persist saved routes, know about group names or choose an AI model. ipFeat writes those choices into the live policy and stores them in its encrypted configuration backup. IPv6 rejection and the direct local IPv4 rules are also generated by ipFeat, not by the prompt code.

## Traffic accounting

The macOS supervisor sets `IPFEAT_TRAFFIC_PATH` only for the patched engine's `run` process. This activates sing-box's existing connection tracker without enabling an HTTP controller. The tracker records upload and download byte deltas from TCP and UDP flows with IPv4 destinations. It uses the outbound actually selected when the flow began, including domain overrides and saved process choices. DNS outbounds and IPv6 are excluded. A flow with no verified owner contributes to its route total but not to any program total.

Every two seconds, and on a clean shutdown, the tracker writes `traffic-stats.json` atomically in the user's ipFeat application support directory. The file retains a stable source ID across engine restarts and stores the local calendar day, outbound tag, ordered owner and verified ancestor executable paths, and byte counts. It does not store destination addresses, domains or packet contents. Each short-lived flow contributes its final delta on close; long-lived flows are checkpointed every two seconds. A crash can lose traffic since the last checkpoint. A damaged statistics file disables accounting and logs an error without stopping routing. The file is mode `0600` and owned by the application-support directory's user.

ipFeat maps each entry to the nearest registered program in the verified owner/ancestor path list. Route and program totals are separate views over the same byte counts. Reset buttons store independent per-day baselines in `traffic-history.json`; they do not rewrite the engine's counters. Encrypted backup version 4 contains those baselines plus each distinct statistics source. An archive restored on the same Mac skips the source ID already present in its live statistics file, avoiding duplicate totals. Traffic outside sing-box, including connections that bypass its TUN, cannot be counted.

## Porting and verification

1. Pin the exact upstream commit and review all 33 files above against the new APIs, process structures, traffic tracker and rule compiler. Recheck Darwin `proc_bsdinfo` layout, socket-owner lookup and physical route selection. A matching sing-box version number or a clean textual apply does not establish compatibility.
2. Port the policy CLI, startup validation, 250 ms watcher, atomic routing table swap, ancestor matcher, process attribution and prompt protocol together. Update the `ipFeat patch` marker in `cmd_version.go`; ipFeat uses this marker and the installed engine path to detect a compatible local patch.
3. Update `scripts/build-patched-sing-box.sh`, `scripts/build-app.sh`, `scripts/install-patched-engine.sh`, `EngineManager.swift` and `SingBoxSettingsView.swift` to the new revision. Rebuild the bundled binary, regenerate its SHA-256 file and sign the app. Preserve the official engine for rollback and keep automatic official updates disabled while the patched engine is active.
4. Run the Go tests for process identity, ambiguous UDP ownership, the login bridge, `sudo` boundary, ancestor rule compilation, live policy, private and public IPv4 prompts, delayed replies, saved route deletion, route-interface selection, traffic checkpoints and restart persistence. Run Swift generator, statistics and backup tests; validate both base and policy with the patched `sing-box check`.
5. On a live TUN, verify that editing and bulk moving app or group rules does not restart the engine or drop unrelated existing flows. Check `curl -4 https://api.ipify.org` from iTerm2, public and local SSH, a saved unlisted process across two launches, **Use once** across two launches, a deleted saved route in an already-running process, a prompt left open beyond 20 seconds, independent resets for a program and a route, statistics after closing ipFeat, statistics after engine restart, and rollback to the official engine.

Prompt interception requires the patched local engine and a running ipFeat. The per-app child prompt is enabled by default for newly added apps. Revision 13 added first-interception setup and per-connection requests; revision 14 blocks unconfirmed flows on channel failure and acknowledges applied policies; revision 15 exempts verified system DNS from prompts. Revision 16 applies the saved policy if the prompt channel is unavailable and restores the standard local dialer. Revision 17 makes local requests independent of the other prompt options and applies a saved choice to matching queued requests. Revision 20 sends local IPv4 directly and limits prompts to external destinations. The built-in configuration uses the macOS system resolver. PF redirects private IPv4 TCP and UDP from user sockets with UID 500 and above. Flows outside the managed TUN can follow their macOS routes. Traffic that never enters `ipfeat-tun`, including loopback handled on `lo0`, cannot trigger a sing-box prompt.
