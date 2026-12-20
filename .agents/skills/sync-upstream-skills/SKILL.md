---
name: sync-upstream-skills
description: Sync local skills from upstream GitHub repositories defined in sources.yaml with dry-run diff previews and protected-skill guards. Use when the user asks to sync, pull, or update skills from upstream template or skill repos.
disable-model-invocation: true
---

# Sync Upstream Skills

Sync mapped skills from the upstream repositories listed in [sources.yaml](sources.yaml) into `.agents/skills/` and `.opencode/skills/`.

## Workflow

1. **Preview changes (dry run)**

   Run the bundled script in dry-run mode first:

   ```bash
   bash .agents/skills/sync-upstream-skills/scripts/sync.sh --dry-run
   ```

   Optional flags:
   - `--diff`: include unified diffs for updated skills.
   - `--source <id>`: sync only one upstream repo (for example `--source mattpocock-skills` or `--source intent-driven-template`).

2. **Review and confirm**

   Show the user the grouped dry-run summary:
   - Updated target paths
   - New target paths
   - Unchanged count
   - Protected skills (never touched)
   - Unmapped upstream skills (reported for optional opt-in; never copied automatically)

   If there are updates, summarize what changed (run with `--diff` if needed) and ask the user to confirm before writing any files.

3. **Apply after confirmation**

   ```bash
   bash .agents/skills/sync-upstream-skills/scripts/sync.sh --apply
   ```

   Pass `--source <id>` if the user scoped the sync to a specific repository.

4. **Leave uncommitted for review**

   Do not commit or push automatically. Run `git status --short` and `git diff --stat`, then print a suggested commit command for the user.

## Adding an Upstream Repo or Skill

Edit [sources.yaml](sources.yaml) without changing this file:

```yaml
  - id: my-skills-repo
    repo: https://github.com/owner/repo.git
    branch: main
    discover_dir: skills
    skills:
      - name: example-skill
        from: skills/example-skill
        to:
          - .agents/skills/example-skill
```

## Rules

- Assign each skill to one upstream source in `sources.yaml` so two repos never overwrite each other.
- Never map or overwrite skills listed under `protected:` in `sources.yaml`.
- Sync skills only. Do not touch non-skill template files (`openspec/`, `.opencode/agent/`, `AGENTS.md`).
- Always run `--dry-run` and get user confirmation before running `--apply`.
