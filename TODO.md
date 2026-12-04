# TODO

The roadmap agreed on 2026-12-03. Vocabulary is defined in `GLOSSARY.md`, and decisions are recorded in `docs/adr/`.

**Workflow:** one branch per item, worked in order. Each branch merges to `main` before the next one starts.

**Order of every migration pass:** discover → renames → create missing →
health check → repair → prune (`FORCE_SYNC`) → report/notify. Renames run
before pruning; otherwise `FORCE_SYNC` deletes a renamed repo's mirror and then
creates it again from scratch.

**`DRY_RUN=Yes`** runs the health check and rename detection and reports what
it would change. It makes no changes and sends no notification.

## 1. ~~Merge `feature/cron-scheduler`~~ (done 2026-12-03)

## 2. ~~Get the E2E suites green~~ (done 2026-12-03)

12/12 passing against Forgejo 15 on Fedora aarch64; four test bugs fixed on the
way. Still open: watch CI go green on a runner, including `multiarch`, which
needs QEMU. That happens on the first push.

## 3. ~~Push mirrors duplicate on every re-run~~ (done 2026-12-03)

## 4. ~~Per-call curl timeouts, and keep tokens out of `ps`~~ (done 2026-12-03)

## 5. ~~Exit code reflects the whole pass~~ (done 2026-12-03)

Also made `FORCE_SYNC` touch only managed repos (it used to consider every
repo the token could see, first page only), and made it skip GitHub-disabled repos.

## 6. ~~Health report~~ (done 2026-12-03)

## 7. ~~Repair (`REPAIR_MIRRORS=Yes`)~~ (done 2026-12-03)

## 8. ~~Follow GitHub renames~~ (done 2026-12-03)

## 9. ~~Notifications~~ (done 2026-12-03)

Fires on any non-zero exit, including early ones. Plain text suits ntfy; Gotify, Slack and Discord need a relay.

## 10. ~~Migrate more than git data~~ (done 2026-12-03)

Forgejo v15 drops issues, pull_requests, labels, milestones and releases on mirrors; wiki and lfs survive. Extras need `service: "github"`.

## 11. ~~Publish the image~~ (done 2026-12-03, pending the first push)

A `publish` job in `ci.yml`, gated on every other job. It has not run yet; it
will on the first push to `main`. The GitHub package may need its visibility
set to public once, under the package's settings.
