---
name: tasks
description: "Split a request that needs several distinct steps into a short list, show it to the user with the task_list tool, and mark each step as you finish it. Works for code (implement, test, fix), documents and deliverables, and personal organization (a move, a trip, a week of chores). Skip it for one-step requests."
---

# Work through a task list

Use this when a request needs two or more distinct steps, or when the user asks to see the steps. For a single step, just do it.

## Why the list matters

The list is a live view for the user: they watch each dot fill while you work, and it tells them where you are without reading every tool call. A list updated only at the end shows nothing they did not already know. Pace it with the work.

## Split the work

- **2 to 8 steps.** Merge small ones; split one that hides several outcomes.
- **Each step is an outcome you can check**, not an activity: "Tests pass after the fix", "Van booked for Saturday", not "Work on tests" or "Think about the van".
- **Start with a verb, keep it short**, in the user's language.
- **In order.** Put first what the others depend on. Checking the result is a step of its own when it matters (build, test, proofread, confirm with someone).
- If you are unsure how to proceed, load the `plan` skill first, then split the chosen plan.

## Keep it current

1. **Create the list before the work starts**: `task_list` with `action: set`, a short `title` (the goal) and the `steps`. A quick look to understand the request is fine first (list a folder, read the brief); real analysis is already a step, so put it in the list.
2. **When you begin a step**, call `update` with its number and `state: active`.
3. **When it ends**, call `update` with `state: done` right away, then begin the next one.

Updates belong at the moment things happen, interleaved with the work. When one action honestly completes two steps at once, marking both is fine; just do it when it happens, not as a catch-up at the end.

The tool's reply shows the list and the next step: use it to check where you are.

## Honesty

- **Done means done.** A step that failed or could not be checked stays not done; say why in your reply.
- **If the plan changes**, call `set` again with the new steps and say in one line what changed.
- **If you are blocked** (missing information, a decision only the user can make, an error you cannot fix), stop on that step, leave it not done, and ask.
- Steps the user must do themselves (sign, pay, call someone) go in the list too; leave them not done and tell the user they are theirs.

## Final reply

After the last step: what is done, what is not and why, and what the user should check or do next. Keep it short; the list already shows the progress.
