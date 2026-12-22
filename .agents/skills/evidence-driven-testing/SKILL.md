---
name: evidence-driven-testing
description: >-
  Agent-only policy requiring real, recorded proof that changed behavior actually runs before a ship task claims done.
  Use before appending `done:` on any ship task whose definition of done is directly observable by running something - a UI change, a changed CLI or script behavior, a changed API response, or a changed file output.
user-invocable: false
metadata:
  internal: true
---

# evidence-driven-testing

This skill is the single policy owner for pre-done behavioral proof on a ship task.
Passing automated tests and lint prove the code runs correctly in isolation, not that the changed behavior works the way a human watching it would observe.
This requirement supplements no-mistakes's own automated gates and the existing "test it in the browser before claiming success" expectation; it never replaces them.
It does not apply to changes with no observable runtime behavior: a pure internal refactor, a doc-only change, or config scaffolding with nothing yet to run.

## Policy

Before appending `done:` on a ship task whose definition of done is directly observable by running something, the implementing worker must do all four of the following.

1. **Exercise it for real.** Actually run or drive the changed behavior end to end rather than relying only on unit or automated tests: open the running app, hit the changed endpoint, invoke the changed CLI flag. Capture a concrete before state (what happened pre-change, when feasible) and an after state (what happens now).
2. **Record evidence fit to the change.** For a CLI, script, or API change, capture the exact commands and their real output. For a UI change, capture a screenshot or short sequence of screenshots taken with `chrome-devtools-axi`, or the project's own equivalent tool, driving a real running instance the same way the `/run` skill does. Never fabricate or describe a screenshot without taking one.
3. **Surface it where a human will see it.** Quote or attach that evidence in the PR description, or wherever the task's delivery mode surfaces a human-readable report, before the task is considered done. A status line alone does not satisfy this; status lines get lost.
4. **Attest freshness.** State explicitly that the proof is real and was produced this run, not carried over from an earlier attempt or guessed. When reusing evidence from a prior attempt, say so and justify why it still applies to the current code.

Skipping all four because the task "obviously works" is exactly the gap this skill closes; the point is a recorded observation, not an inference from reading the diff.
