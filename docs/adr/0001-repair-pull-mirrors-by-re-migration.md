# Repair pull mirrors by re-migrating, not by editing the credential

Forgejo v15 has no API for changing a pull mirror's credential. Only the repo's web settings form can change it, and that form needs a logged-in session and a CSRF token. Gitea added this to its API, but Forgejo has not adopted it. A broken pull mirror is therefore repaired by migrating it again with the current GitHub token, and only when the operator explicitly turns this on (`REPAIR_MIRRORS=Yes`).

## Considered options

- **Script the web settings form.** This keeps data that exists only on Forgejo. It was rejected because the tool would need the operator's Forgejo password, it cannot work for accounts with 2FA, and it breaks whenever Forgejo changes its HTML.
- **Re-migrate (chosen).** This uses only the API. It discards anything that exists only on Forgejo, such as local issues, stars, topics and webhooks. That is acceptable because a mirror is treated as a disposable copy of GitHub.

## Consequences

- The repair migrates to a temporary name first. It deletes the broken mirror and renames the new copy into place only after the new migration succeeds. A failed repair must never leave the repo missing.
- No repair is attempted unless the current token can read the repo on GitHub. When it can't, the token is the problem, and the report says so.
- Revisit this decision if Forgejo adds credential fields to `PATCH /repos/{owner}/{repo}`.
