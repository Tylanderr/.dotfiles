---
description: "Split the current branch into one GitHub stack of PRs (gh-stack) on a base branch: plans, then builds, tests, pushes and opens them (no approval prompts). Usage: /split-prs <base-branch> [key: value ...]"
agent: pr-split
---

mode: run
base: $1
Raw arguments (the first token is the base branch; parse any remaining `key: value` tokens as options): $ARGUMENTS
