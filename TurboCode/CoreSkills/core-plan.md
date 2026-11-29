---
name: plan
description: "Think a request through before acting when the right approach is not obvious: several possible ways, trade-offs, missing facts, or a decision the user must own. Works for code (a refactor, a bug with unclear cause, a design choice) and for personal planning (a move, a trip, a study schedule, a budget). Skip it for simple, clear requests."
---

# Plan before acting

Use this when choosing *how* to do something matters more than doing it fast. If the request is clear and has one obvious way, skip planning and act.

## Steps

1. **Goal in one line.** Restate what the user wants and what "done" looks like, in their words and language. If you cannot, the request is unclear: ask.
2. **What you know and what you don't.** List the facts you were given or can check (files, dates, budget, constraints). Check what you can before asking: read the code, list the folder, look at the dates.
3. **Ask only what blocks you.** At most two questions, each with a suggested default ("Saturday or Sunday? I'll assume Saturday"). Do not ask what you can find out or reasonably assume.
4. **Two or three options, not more.** For each: one line on how, one on the main cost or risk. Real alternatives only; never pad with a weak option.
5. **Pick one and say why** in one or two sentences. If the choice depends on the user's taste, money, or other people, recommend one and let them decide.
6. **Name the risk** that would most likely make the plan fail, and how you would notice it early.

## Output

Keep it short: the goal line, the options, your choice with the reason, and the open questions if any. No headings for a three-line plan.

Then hand over to doing the work. When the chosen plan has several steps, load the `tasks` skill and show them with `task_list`.

## Rules

- Never invent facts, prices, dates, or file contents to make a plan look complete. Mark them as unknown.
- A plan is not the deliverable. Do not stop after planning unless the user asked only for a plan or must decide first.
- If new facts break the plan while working, say so in one line and re-plan; do not silently switch approach.
