---
description: "Rewrite the current branch's commits since a base branch into small logical commits on a new local <branch>-restacked branch, matching the repo's commit style (never pushes, original branch untouched). Usage: /restack-commits [<base-branch>] [key: value ...]"
agent: commit-restack
---

Restack the current branch.
base: $1
Raw arguments (if the first token is not a `key: value` pair, it is the base branch; parse any `key: value` tokens as options; ignore anything else): $ARGUMENTS
