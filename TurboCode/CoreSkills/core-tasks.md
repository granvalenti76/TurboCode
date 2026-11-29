---
name: tasks
description: "How to split any operation into steps, show them with the task_list tool, and keep them current so the user always sees where you are. Works for code, research, documents and deliverables, and personal organization (a move, a trip, a week of chores)."
---

# Work through a task list

Using task_list is mandatory for any operation. Judge the steps by the work you will actually do, not by how short the request sounds: "a handful of this week's news" means searching, checking dates and sources, choosing, and writing.

## Why the list matters

The list is a live view for the user: they watch each dot fill while you work, and it tells them where you are without reading every tool call. A list updated only at the end shows nothing they did not already know. Pace it with the work.

## Split the work

- **The smallest meaningful split**, 1 to 8 steps. Merge trivial ones; split one that hides several outcomes. Investigating something, checking an assumption or a dependency, each change you can verify on its own, and verifying the result are usually steps of their own.
- **Each step is an outcome you can check**, not an activity: "Tests pass after the fix", "Van booked for Saturday", not "Work on tests" or "Think about the van".
- **Start with a verb, keep it short**, in the user's language.
- **In order.** Put first what the others depend on. Checking the result is a step of its own when it matters (build, test, proofread, confirm with someone).
- If you are unsure how to proceed, load the `plan` skill first, then split the chosen plan.

## Keep it current

1. **Create the list before the work starts**: `task_list` with `action: set`, a short `title` (the goal) and the `steps`. A quick look to understand the request is fine first (list a folder, read the brief); real analysis is already a step, so put it in the list.
2. **When you begin a step**, call `update` with its number and `state: active`.
3. **When it ends**, call `update` with `state: done` right away.
4. **Reassess before the next step.** A failure, a missing dependency, or a wrong assumption is new work: add it (see below) before you continue.

Updates belong at the moment things happen, interleaved with the work. When one action honestly completes two steps at once, marking both is fine; just do it when it happens, not as a catch-up at the end.

The tool's reply shows the list and the next step: use it to check where you are.

## Honesty

- **Done means done.** A step that failed or could not be checked stays not done; say why in your reply. An investigation, change, or check you did not finish is not done just because you moved on.
- **Do not hide work.** A distinct piece of work gets its own step; do not fold it into another to keep the list short.
- **When you find new work or the plan changes**, call `set` again with the full list, old steps included: steps with an unchanged title keep their state. Say in one line what changed.
- **If you are blocked** (missing information, a decision only the user can make, an error you cannot fix), stop on that step, leave it not done, and ask.
- Steps the user must do themselves (sign, pay, call someone) go in the list too; leave them not done and tell the user they are theirs.

## Final reply

After the last step: what is done, what is not and why, and what the user should check or do next. Keep it short; the list already shows the progress.
