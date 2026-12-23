claude 2.1.357 | codex 0.177.3 | pi 0.85.0

| Runtime | Layout | Launched from | Listed at start | In first prompt | Added after nested read |
|---|---|---|---|---|---|
| claude | real | parent workspace | parent-claude | parent-claude | root-claude, child-claude |
| claude | real | worktree root | root-claude | root-claude | child-claude |
| claude | real | worktree child | child-claude, root-claude | root-claude, child-claude | - |
| claude | real | primary root | primary-only-claude, root-claude | root-claude, primary-only-claude | child-claude |
| claude | real | worktree without skill dirs | primary-only-claude, root-claude | root-claude, primary-only-claude | - |
| claude | real, reads repo/top.txt | parent workspace | parent-claude | parent-claude | root-claude |
| claude | real, --add-dir repo | parent workspace | parent-claude, root-claude | parent-claude, root-claude | child-claude |
| claude | dir-link | worktree root | root-claude | root-claude | child-claude |
| claude | skill-link | worktree root | root-claude | root-claude | child-claude |
| claude | shared: .claude+.codex | repo root | shared | shared | - |
| claude | shared: .claude+.agents | repo root | shared | shared | - |
| claude | shared: all four | repo root | shared | shared | - |
| codex | real | parent workspace | parent-agents, parent-codex | parent-codex, parent-agents | unknown (no turn run) |
| codex | real | worktree root | root-agents, root-codex | root-codex, root-agents | - |
| codex | real | worktree child | child-agents, child-codex, root-agents, root-codex | root-codex, root-agents, child-codex, child-agents | - |
| codex | real | primary root | primary-only-agents, primary-only-codex, root-agents, root-codex | root-codex, root-agents, primary-only-codex, primary-only-agents | - |
| codex | real | worktree without skill dirs | - | - | - |
| codex | real, untrusted | worktree root | root-agents, root-codex | root-codex, root-agents | unknown (no turn run) |
| codex | dir-link | worktree root | root-agents, root-codex | root-codex, root-agents | - |
| codex | skill-link | worktree root | root-agents, root-codex | root-codex, root-agents | - |
| codex | shared: .claude+.codex | repo root | shared | shared | - |
| codex | shared: .claude+.agents | repo root | shared | shared | - |
| codex | shared: all four | repo root | shared | shared | - |
| pi | real | parent workspace | parent-pi, parent-agents | parent-agents, parent-pi | - |
| pi | real | worktree root | root-pi, root-agents | root-agents, root-pi | - |
| pi | real | worktree child | child-pi, child-agents, root-agents | root-agents, child-agents, child-pi | - |
| pi | real | primary root | primary-only-pi, root-pi, primary-only-agents, root-agents | root-agents, root-pi, primary-only-agents, primary-only-pi | - |
| pi | real | worktree without skill dirs | - | - | - |
| pi | real, untrusted | worktree root | - | - | - |
| pi | dir-link | worktree root | root-pi, root-agents | root-agents, root-pi | - |
| pi | skill-link | worktree root | root-pi, root-agents | root-agents, root-pi | - |
| pi | shared: .claude+.codex | repo root | - | - | - |
| pi | shared: .claude+.agents | repo root | shared | shared | - |
| pi | shared: all four | repo root | shared | shared | - |
