# GitHub → Forgejo migration

Copies a GitHub account's repositories into a Forgejo instance and keeps that set of copies in line with GitHub over time.

## Language

### Runs

**Migration pass**:
One complete execution of the tool against a GitHub account: discover repos, create what is missing, repair, prune, report.
_Avoid_: sync, run (alone), job

**Scheduled run**:
A migration pass started by the container's cron schedule rather than by a person.
_Avoid_: cron job, tick

### Repositories

**Pull mirror**:
A Forgejo repo that periodically fetches from its GitHub source; GitHub is the source of truth.
_Avoid_: mirror (when direction matters)

**Push mirror**:
A Forgejo repo that pushes its changes to GitHub; Forgejo is the source of truth.

**Clone**:
A one-time copy of a GitHub repo with no ongoing link to its source.
_Avoid_: migration, import

**Managed repo**:
A Forgejo repo that this tool considers its own: owned by the configured Forgejo owner and migrated from the configured GitHub account. Anything else on the instance is never changed or deleted.
_Avoid_: our repos, migrated repos

**Mirror credential**:
The GitHub token Forgejo stored for a mirror when the mirror was created. It is separate from the token the tool currently has configured.
_Avoid_: auth, key, password

### Health

**Broken mirror**:
A mirror that is no longer syncing with GitHub. A pull mirror counts as broken when Forgejo is still behind GitHub well after its sync interval. A push mirror counts as broken when Forgejo has recorded an error for it.
_Avoid_: stale mirror, failed mirror

**Repair**:
Making a broken mirror use the current GitHub token again. For a pull mirror this means migrating it again, which discards anything that exists only on the Forgejo side.
_Avoid_: refresh, re-auth, fix
