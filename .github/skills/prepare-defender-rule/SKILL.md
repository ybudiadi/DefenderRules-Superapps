---
name: prepare-defender-rule
description: Recommend metadata and prepare a reviewed Defender rule from KQL.
disable-model-invocation: true
---
Help the user author a Microsoft Defender custom detection from their KQL. Read
`schemas/rule.schema.json` and the rule lifecycle and historical preflight
sections of `README.md`. Do not send the query or repository contents to an
external service.

Recommend a description, severity, schedule, and MITRE tactic and **parent**
technique based on the query and the user's context. Explain the rationale and
uncertainty; do not claim that syntax, MITRE mapping, alert volume, or tenant
compatibility has been verified. Ask for the missing stable ID, display name,
unique alert title, device column mapping, and any context needed for a
responsible recommendation. Recommend a disabled initial status. The query
must preserve the required event and mapped columns. If the query is outside
the documented historical preflight subset, explicitly identify the blocker
instead of promising that the check will pass.

Present the full proposed KQL and metadata, including all recommended values,
and ask the user to approve or change them. Do not write files, create a PR,
or deploy before the user explicitly approves the proposed rule.

After approval, write `rule-sources/<id>.kql` and
`rule-sources/<id>.metadata.json`. The metadata has the normal rule structure
but omits `queryCondition`; never invent or change the approved KQL. Run
`./scripts/New-DefenderRule.ps1 -Id <id>` to preview the exact generated JSON
and show it to the user. Ask for explicit approval of that JSON before running
the same command with `-Write`. Run `./scripts/New-DefenderRule.ps1 -Check`
and the offline rule validation, then show the user the changes for a separate
reviewed PR. Never deploy or enable the rule without separate authorization.
