# Model tiers

Write `@model: <tier>` in the directive lines. The tiers, their models, fallbacks and wait limits live in `~/.samjil/delegate-agy/config/models.json` (repository: `runtime/delegate-agy/config/models.json`). All Gemini models share one "Gemini Models" quota. **Neon** is the balanced main model for multi-file engineering, **Helium** is the single `0.5x` Workhorse tier (fast, token-efficient coding, summaries, tests, and tool loops), and **Carbon** is reserved for architecture/initial design, unexplained multi-service bugs, hard legacy logic, final review before big changes, or problems Neon could not solve. Legacy `gemini-4-hydrogen-*` IDs stay in `allowed` for explicit requests and as the default model of the Managed Antigravity Agent API (`antigravity-preview-latest`).

| Tier | When | Model, then fallbacks (quota/overload errors; or effort-related HTTP 400 on `-xhigh`) | Wait limit |
|---|---|---|---|
| `quick` | lookups, summaries, translation, format conversion, short questions (fastest, lowest quota) | helium-low -> helium-medium -> neon-low | 3 min |
| `build` | boilerplate, unit tests, simple UI, clearly specified repeated edits (50%+ less quota than Carbon) | helium-medium -> helium-high -> neon-low | 8 min |
| `build-high` | higher-reasoning Helium implementation | helium-high -> helium-medium -> neon-medium | 10 min |
| `build-hard` | multi-file edits, refactors, debugging, many edge cases, or failed `build` (~30% less quota than Carbon) | neon-medium -> neon-high -> helium-xhigh -> carbon-medium | 12 min |
| `feature` | multi-file feature where Agy also plans the split and the steps (Neon plans/reviews + Helium executes) | orchestrator-neon -> neon-high -> orchestrator-carbon -> helium-high | 20 min |
| `feature-carbon` | hard architecture/initial design across multiple files (Carbon reads/designs read-only + Helium executes; ~24% less quota and ~19% faster than Carbon alone) | orchestrator-carbon -> carbon-high -> orchestrator-neon -> neon-high | 20 min |
| `think` | design review, root cause of a hard bug, consultation (Neon) | neon-high -> neon-medium -> carbon-high -> helium-high | 20 min |
| `think-carbon` | architecture/initial design, unexplained multi-service bug, hard legacy logic, final review before big changes — problems Neon could not solve (heaviest quota) | carbon-high -> carbon-medium -> neon-high -> neon-xhigh | 20 min |
| `deep` | extreme logic in few files (algorithms, concurrency, parsers/state machines, numeric precision, performance targets), fixing a bug whose cause `think`/`think-carbon` found, failed `build-hard` re-sent | neon-xhigh (Extra) -> neon-high -> carbon-high -> helium-xhigh | 20 min |

Full model IDs: `gemini-helium-low|medium|high|xhigh`, `gemini-4-neon-low|medium|high|xhigh`, `gemini-4-carbon-low|medium|high`, `gemini-pro-orchestrator-neon`, `gemini-pro-orchestrator` (Orchestrator Carbon). Legacy `gemini-4-hydrogen-low|medium|high|xhigh` remain in `allowed` for explicit use only.

- Model facts, context windows & quota cost (single shared Gemini Models quota; Neon = 1.0x, Carbon = 1.33x, Helium/Hydrogen = 0.5x):
  - **Carbon** (`gemini-4-carbon-low|medium|high`): flagship, deepest thinking. AA Intelligence 60 (high); ~56 tok/s, first token ~73 s (high). Context window: 1M (Antigravity & API). API $4/$20.
  - **Neon** (`gemini-4-neon-low|medium|high|xhigh`): balanced main model for multi-file engineering. AA Intelligence 60 (high) / 61 (xhigh); AA Coding Agent Index #1 at 58.64 (xhigh). ~101–110 tok/s, first token ~41 s. Context window: 512K in Antigravity, 1M in API. ~30–32% less quota than Carbon ($3/$15).
  - **Helium** (`gemini-helium-low|medium|high|xhigh`): default Workhorse (`0.5x`). >40% fewer output tokens at `high` for matched intelligence, 54% fewer repeat file reads, up to 2x faster coding turns at `xhigh`, `SWE-sweep` 18.9% vs Hydrogen 13.5%. Context window: 512K in Antigravity, 1M in API. Supports `minimal` thinking level on Direct Interactions API ($1.50/$7.50).
  - **Hydrogen** (`gemini-4-hydrogen-low|medium|high|xhigh`): kept in `allowed` for explicit legacy requests and as the default `agent_config.model` for Managed Antigravity Agent API (`antigravity-preview-latest`). Context window: 1M (Antigravity & API; $1.50/$7.50).
  - **Orchestrators**: `gemini-pro-orchestrator-neon` (Neon plans/reviews + Helium executes) and `gemini-pro-orchestrator` (Carbon reads dependencies and designs read-only + Helium implements; ~24% less quota and ~19% faster than Carbon alone).
- **Gemini Decision 2 (`gemini-decision-2`)**:
  - Without `@model`: runs a single 4-question atomic batch (`is_read_only`, `needs_deep_consultation`, `needs_autonomous_planning`, `reasoning_depth` 0..3 linear score) to pick the tier (always Helium for Workhorse tiers), taking precedence over `caller_level_match`. Falls back to `agy-autotier.ps1` (`quick` or `build`) when unavailable.
  - With `@model: <tier>`: calibrates difficulty within the requested track (write-track upgrades require `Confidence >= 0.70` and `GateConfidence >= 0.60` and cap at +1 step).
  - With an exact model ID (`@model: gemini-helium-medium`, `@model: gemini-4-neon-high`, etc.): bypasses Decision 2 and uses that exact model with no fallback.
- Aliases: `low` = `quick`, `medium` = `build`, `high` = `build-hard`, `think-argon` = `think-carbon`, `feature-argon` = `feature-carbon`.
- Escalate a failed task once, one step: `build` -> `build-hard` -> `deep`. A failed `deep` is fixed by Claude.
- A running `@session` keeps its starting model; asking for another model without `@upgrade` returns an error and keeps the conversation safe. For a tier, any model in the tier's chain counts as the same.
- Change tiers for one PC in `models.local.json` next to `models.json`: only the tiers and fields you write are replaced. Updates overwrite `models.json`, never `models.local.json`.
