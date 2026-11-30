# Security policy

## Supported versions

The default branch is the supported version. This repository contains configuration and asset definitions; runtime security also depends on Workato workspace permissions, connections, API Gateway authorization, and token scope.

## Reporting a vulnerability

Please do not open a public issue for a suspected vulnerability or an exposed credential.

Use [GitHub Private Vulnerability Reporting](https://github.com/rkawaishi/workato-ops-mcp/security/advisories/new) when available. If it is unavailable, contact the repository owner privately through GitHub and include:

- a description and impact;
- reproduction steps or a minimal proof of concept;
- affected files, versions, or Workato asset identifiers; and
- any evidence that a credential may have been exposed.

If a Workato token or connection secret is exposed, revoke or rotate it in Workato immediately, then report the incident privately. Do not paste the secret into the report.
