# Contributing

## Before opening a change

1. Read the README and confirm that the change is limited to the additive Skill/API Gateway assets.
2. Never commit Workato tokens, connection secrets, `.wk` state, exported credentials, or real customer data.
3. Keep generated asset JSON valid and preserve the existing naming conventions.

## Pull requests

- Use a focused branch and a clear pull request description.
- Explain the Workato asset(s) affected and how the change was validated.
- Include the relevant validation output or a short manual test description.
- Do not include secrets in the issue, pull request, logs, or screenshots.

Every pull request is checked by the repository's JSON and credential-pattern validation workflow.

## Workato-specific changes

Changes that require a Workato workspace, connection, custom connector release, or API Gateway deployment must describe the required manual steps. Do not embed workspace-specific credentials or assume that a public checkout has access to the trial environment.
