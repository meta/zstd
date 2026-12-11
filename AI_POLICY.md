# AI Tool Use and Pull Request Policy

Based on [LLVM's AI Tool Use Policy](https://llvm.org/docs/AIToolPolicy.html).

## A human must be involved

You may use LLMs and other tools to help you work.
You may not let them act for you.

The core principle: a human wrote the pull request description, and can explain
and defend the code.

* **No automated contributions.** Every issue and pull request must be submitted
  and shepherded by a human that takes full responsibility.
* **Be concise.** All issues and PR descriptions must be human written and concise.
  Do not paste unreviewed LLM output into issues or comments. Any AI-generated text
  must be clearly marked as such, and not mixed with human communication.
* **Disclose AI usage.** State in the pull request description which tools were used,
  and for what.
* **No trivial changes.** Trivial changes that can be one-shot by an AI agent should
  be avoided, as it is more efficient for the maintainers to submit their own PR than
  review yours. Please submit an issue instead, and ask the maintainers if you should
  open a PR.

## Discuss larger changes first

Open an issue and get a maintainer's agreement before sending a pull request for
a new feature, an API change, or a non-trivial optimization or refactor.
Link that issue in the pull request description.

Bug fixes and build fixes for a problem you hit yourself are welcome without prior
discussion, if they are clean and verified (see CONTRIBUTING.md).

We reserve the right to close, without review, any unsolicited pull request,
especially one that should have been discussed first. We may not review changes
we did not agree to beforehand, and we do not want to waste your time on a change
we cannot accept. That said, we will still try to review good-faith,
human-submitted pull requests.

If you are unsure whether a change is wanted, open an issue and ask.

## Enforcement

We may close or remove any contribution that violates this policy,
without further explanation.
Repeated violations may result in being blocked from the project.
