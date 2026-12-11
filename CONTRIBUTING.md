# Developing Pixel Perch

Work in small pull requests against `main`. Each PR should deliver one behavior or answer one technical question. Use a branch such as `codex/session-discovery`, open a draft when there is something to review, and squash merge after the checks pass and the change has been reviewed.

## Working with Codex

Start with **GPT-6.2 Sol at medium reasoning** for a feature, bug fix, or regression test. Raise the reasoning effort when a task spans several steps and needs repeated verification. Use **GPT-6.2 Astra** when a decision is expensive to reverse or a failure crosses several boundaries, such as missing hook events combined with reused terminal identifiers.

Give each task the behavior, constraints, and a way to verify it. Record decisions that affect future work in [the architecture](ARCHITECTURE.md). Keep the PR description focused on the behavior and the evidence.

## Checkpoints

| Checkpoint | Evidence to include in the PR |
| --- | --- |
| Discover local sessions | Start two agent processes in the same checkout and see two distinct live candidates. Verify process exit, missing start events and PID reuse. |
| Focus the exact Terminal tab | Move a tab between windows and verify that it still opens. Close the tab and confirm that selecting its old session leaves the current window alone. |
| Build the quiet menu bar | Replay a burst of session events while typing in another app. Confirm that the shelf never takes focus or opens by itself. |
| Connect an agent | Verify first-time setup, reconnect, and disconnect with unrelated hooks present. Test the flow when the user declines Automation access. |
| Add Codex through the same interface | Compare equivalent Claude Code and Codex events and verify the resulting session states. |

Run the package checks locally when the package exists. Include a short manual Mac test when a change touches Terminal, onboarding or the menu bar. Attach a screenshot or short recording for visible changes. Keep a regression case for failures we can reproduce, such as duplicate events or a late event arriving after a session exits.
