# AGENTS.md — Rules for coding agents working on Nyxt

> This file is the canonical agent rule set for this repository. It operationalizes
> `developer-manual.org` (the upstream source of truth for conventions), `INSTALL`,
> `README.org`, `.github/pull_request_template.md`, and `.dir-locals.el`.
> If this file and `developer-manual.org` ever disagree, the manual wins — fix this file.
> Written in English because the project mandates American spelling (see §4).

## 0. Project snapshot (verify before assuming)

- Nyxt 5.2.0 — an extensible, keyboard-driven web browser written in **Common Lisp**,
  targeting **SBCL only**. It is a Lisp process/image driving a web engine over CFFI;
  the browser behavior (buffers, windows, modes, commands, prompts) is Lisp, the
  rendering is not.
- Default renderer is **CEF** (`NYXT_RENDERER=cef`, via `cl-cef`, needs `CEF_ROOT`);
  WebKitGTK is the alternative (`NYXT_RENDERER=gtk`, via `cl-webkit2`, needs WebKitGTK ≥ 2.36).
  Windows support is "in development" — do not assume a Windows build/run works.
- Build system: **ASDF** (`nyxt.asd` is the single definition of all 21 systems) +
  the in-repo `nasdf` extension (`libraries/nasdf/`) + `makefile`. Dependencies are
  pinned in `ocicl.csv` and fetched by Ocicl into `./ocicl/` (never committed).
- License: BSD-3-Clause. Every file carries an SPDX header — preserve/update it in
  files you touch; do not strip license headers.

## 1. Workflow rules (hard constraints)

1. **Read before editing.** Open the file you will change in full (or the relevant
   class/method region plus callers). Keep diffs minimal and targeted; match the
   surrounding naming, structure, and comment density. Do not refactor code you were
   not asked to touch.
2. **Never commit or push unless explicitly asked.** When asked, follow §8.
   Never `git add -f` ignored paths (see §9).
3. **Pragmatism over creativity** (project motto). Draft the implementation concretely;
   prefer the existing mechanism (class + generic function + hook) over new abstractions.
4. **Verify by execution whenever possible.** Compile/load the touched system and run
   the relevant tests (§7) before declaring success; report exactly what you ran and
   what you could not run (e.g. no display/CEF SDK on this machine). Never claim a fix
   works on the basis of reading alone when a check was feasible.
5. **Evidence before synthesis.** Base claims on files/commits you inspected. If a
   hypothesis fails, say so with the contradicting evidence instead of papering over it.

## 2. Architecture invariants (do not break these)

These are load-bearing design decisions, verified by the 5.0 renderer replacement
(Electron was removed without touching core code):

- **Renderer abstraction.** Core code (`source/*.lisp` outside `source/renderer/`)
  must depend only on the interface classes `renderer-browser/-buffer/-window/-scheme/
  -download/-request-data` (metaclass `interface-class`, **no direct slots allowed**) and
  on the `ffi-*` generic functions defined in `source/foreign-interface.lisp`.
  Never reference concrete engine classes (`cef-*`, `gtk-*`, WebKit/CEF types) from
  core code, and never specialize core methods on them. Engine-specific behavior goes
  in `source/renderer/cef.lisp` or `gtk.lisp` (and `web-extension.lisp` is CEF-only).
- **FFI contract.** New engine capabilities are added as `define-ffi-generic` entries
  with a safe default method (empty or JS-based fallback via `ps-eval`) when an engine
  lacks them, so the other renderer degrades silently instead of erroring.
  Signals are symmetric: `on-signal-*` methods on `buffer` do the generic work, then
  broadcast to each enabled mode. Modes specialize only the signals they care about.
- **Buffers are the unit of content.** Hierarchy: `buffer` → `modable-buffer`,
  `input-buffer`, `document-buffer`, `network-buffer`, `context-buffer`,
  `auxiliary-buffer`; `web-buffer` composes all of them. Respect subclass contracts:
  e.g. `modable-auxiliary-buffer` strips `document-mode`/`base-mode`,
  `prompt-buffer` is `network-buffer + input-buffer + modable-auxiliary-buffer +
  prompter:prompter`. Check `dead-buffer-p` before touching a buffer from async code.
- **Modes are behavior plugins.** Define with `define-mode` (auto-adds `mode` superclass
  and `mode-class` metaclass, which auto-generates a same-named global toggle command).
  `enable`/`disable` use the `cascade` method combination — write only your mode's
  method; the framework cascades to parents automatically. Do not manually call parent
  `enable`. A mode has at most one enabled instance per buffer (`enable :around` guards).
  Keybindings live in per-keyscheme maps (cua/emacs/vi), never branch on keyscheme in code.
- **Commands are generic functions.** `command` is a funcallable `standard-generic-function`
  subclass; users may add `:before/:after/:around` methods to built-in commands.
  First-parameter types (`buffer`/`window`/`mode`/`prompt-buffer`/`panel-buffer` subclasses,
  or none) are the dispatch contract handled by `command-arguments` — declare parameters
  accordingly and rely on graceful `(values nil nil)` rejection when inapplicable.
  `define-command` **requires a one-line docstring without newlines** (enforced at
  load; also the entry point for `describe`/manual generation).
- **User configurability.** Almost every core class uses metaclass `user-class` so
  `make-instance` runs `customize-hook` handlers then `customize-instance`.
  `define-configuration` in user config registers slot handlers on the class's
  `customize-hook` — it affects only *future* instances, never existing ones.
  Reserve the standard `customize-instance` method for end users: internal init goes
  in `initialize-instance :after` (or `slot-unbound`); post-initialization must-fix
  logic goes in `customize-instance :after`.
- **Thread affinity.** All native-widget operations must go through
  `ffi-within-renderer-thread` (GTK: `within-gtk-thread`). Business logic runs via
  `run-thread` (lparallel + `with-protect`), never blocking the renderer/UI thread.
  `prompt-buffer-canceled` is normal control flow — let `with-protect`/`run-command`
  swallow it. Known trap: do not instantiate `input-buffer` from suggestion rendering
  on CEF — it creates/destroys a web view and can take the prompt's view with it
  (see `binding-keys` in `source/input.lisp`).
- **Internal pages.** `nyxt://` pages are `internal-page` commands
  (`define-internal-page` / `define-internal-page-command[-global]` in
  `source/renderer-script.lisp`). Their `page-mode` is enabled on load and disabled
  on navigation away. Remember: **any third-party page can load `nyxt://` URLs** —
  never run anything sensitive directly in a page body.

## 3. Lisp style rules (from `developer-manual.org` — mandatory)

Style guides: Norvig & Pitman and Google Common Lisp Style Guide; symbol naming per
the CLiki naming conventions.

- Prefer `first`/`rest` over `car`/`cdr`.
- Use `define-class`, not `defclass` (except interface classes and metaclass definitions
  themselves, which follow existing examples in `user-classes.lisp`).
- Use `nyxt:define-package` for Nyxt packages (auto-imports `:cl`/`:nyxt` and common
  symbols; provides package-local nicknames `alex/sera/hooks/files/keymaps/...`).
  Prefer `uiop:define-package` for general-purpose packages that must not depend on Nyxt
  (e.g. `nyxt/utilities`, `nyxt/types`, `nyxt/parenscript` — check before changing).
- Export with `export-always` immediately next to the definition (not bulk `export`
  lists at file end — it breaks SBCL reloads and drifts). Class/accessor/predicate
  exports are generated by `define-class` options (`:export-class-name-p` etc.).
- When sensible, declare types with `(-> ...)` (`serapeum:->`). Then the docstring
  need not restate argument/return types.
- Use `maybe` / `maybe*` instead of `(or null ...)` / `(or null (array * (0)) ...)`;
  use `list-of` for typed lists; use `funcall*` for possibly-missing functions.
- Prefer classes over structs. Classes must be usable via a bare `(make-instance 'x)`.
- Slot format (one entry per line, documentation last):

  ```lisp
  (slot-name
   slot-value
   ...
   :documentation "Foo.")
  ```

  If the slot value is the only parameter, write `(slot-name slot-value)`.
- `(setf SLOT) :after` is reserved for "watchers" (run on every set). Do not use
  `:around` for watchers — it can be overridden away.
- Persistent files go through the **nfiles** library (`nyxt-file` hierarchy in
  `source/user-files.lisp`), never ad-hoc `open`/`with-open-file` for app data.
  Lisp data files serialize with `s-serialization` under the `nyxt` package settings.
- Naming: special local variables `%foo%`; predicates always `foo-p` (never `foop`);
  dummy variables `_`; conversion helpers follow existing patterns (e.g. `url`).
- URL/paths: prefer the word **url** over uri. URL values are `quri:uri` objects;
  strings are `url-string`, unnormalized values are `url-designator` (normalize via
  the `url` generic). Paths are `pathname`: send to OS with
  `uiop:native-namestring`, receive/truename with `uiop:ensure-pathname`.
- Errors: prefer `handler-bind` over `handler-case`. **Never handle `T`** — handle
  `error`/`serious-condition`, exceptionally `condition` when an uncontrolled library
  subclasses it directly.
- Keyword parameters follow the pattern `&key (var default var-supplied-p)`.
- Blocking waits are named `wait-on-...`.
- American spelling everywhere, including comments and docstrings.
- Indentation: fill column 80, no trailing whitespace, final newline (`.dir-locals.el`:
  `fill-column 80`, `delete-trailing-whitespace` on save, `require-final-newline`).
  Match the file's existing formatting; never reformat wholesale (see §8).

## 4. Packages, systems, and adding files

- `nyxt.asd` is the single source of truth for systems and component order. **Adding a
  `.lisp` file without registering it in `nyxt.asd` means it does not exist.**
  Mind the serial dependency order (see the `Core`/`Core modes`/`Prompter modes`/`Modes`
  modules) — e.g. a mode inheriting `repeat-mode` must come after it; `mode/base` loads
  late because it references hint symbols. Logical-host pathnames (`#p"NYXT:source;..."`,
  translations set by nasdf + `set-nyxt-source-location`) must keep working when
  `NASDF_USE_LOGICAL_PATHS=false` too.
- New mode checklist: file in `source/mode/` + `nyxt:define-package :nyxt/mode/<name>` +
  component entry in `nyxt.asd` + test file in `tests/mode/` + its component entry.
- New dependencies must be accounted for in the PR (see template): they go through
  Ocicl pinning (`ocicl.csv`), not vendored copies and not Quicklisp calls in code.
  Do not edit `ocicl.csv` by hand to invent versions; use `ocicl install`/the archive flow.
- Assets in `assets/fonts|glyphs|icons` are loaded into `*static-data*` at image build
  time and served via `nyxt-resource:`. **Font file names are hardcoded as URLs in
  `buffer.lisp`/`prompt-buffer.lisp` style literals** — renaming a font requires updating
  those strings in lockstep.

## 5. Comment and documentation rules

- Docstrings are functional API: commands require a one-liner (above); classes/slots
  document intent and customization points; generic functions document the contract
  (specializers must `call-next-method` where stated). The whole manual is generated
  from docstrings/MOP at runtime (`describe.lisp`, `manual.lisp`) —
  `asdf:test-system :nyxt` compiles the manual as a drift check, so broken docstrings fail tests.
- Comments explain *why*, concisely. No long chain-of-thought in comments; keep the
  reasoning in PR descriptions/commit messages instead.
- `developer-manual.org`'s table of contents is auto-generated (`org-make-toc`) —
  do not hand-edit the `:CONTENTS:` block; `README.org` changes follow maintainer style.
- Mark known debt with `TODO:`/`FIXME:` next to the code (existing practice), rather
  than silently working around it.

## 6. Security rules

- `remote-execution-p` (browser slot) defaults to **nil** — never enable it by default
  anywhere. The single-instance Unix socket (`nyxt.socket`) is created `0600`; keep it
  that way. Same caution applies to any future local/IPC control surface (MCP, socket
  eval): authentication + off-by-default for eval-class operations.
- Never log or echo secrets (passwords, TOTP secrets, config contents). Password handling
  goes through `libraries/password-manager/` (`password-pass` / `password-keepassxc` /
  `password-security` backends); credentials are copied to the clipboard via its
  safe-copy helpers, not raw strings.
- Treat all web content, `lisp://` callbacks, and internal-page query params as untrusted
  input. `read-from-string` on user data uses `safe-read` / `*read-eval*` nil settings.

## 7. Build and test rules

- Canonical commands: `make` (build binary, default `NYXT_RENDERER=cef`),
  `make check` ≡ `(asdf:test-system :nyxt)`, `make doc`, `make install`,
  `make integration` (needs X11/display). Or in SBCL from repo root:
  `(asdf:load-system :nyxt/gtk)` / `:nyxt/cef`, then `(nyxt:start)`;
  `(asdf:test-system :nyxt/gtk)` for renderer+core tests.
- **Restart the Lisp image before and after running tests** — tests are stateful
  (manual warns explicitly). REPL tolerance: tests may leave globals mutated.
- PR checklist (enforce it): branch mergeable, new dependencies accounted for,
  documentation up to date, compilation + tests pass, **no new compilation warnings**,
  tests sufficient for the change (new mode/behavior ⇒ test in `tests/`).
- On machines without SBCL/CEF SDK/display (e.g. plain Windows checkout): say so plainly,
  do the strongest checks available (paren balance, `git diff` review, grep for the
  invariants in §2–§4), and mark the rest unverified. Never fake a green build.

## 8. Git and PR rules

- Branches: `master` = development; feature branches for features;
  `<integer>-series` for backports to a major version. Branch off the target, rebase
  onto it right before merging.
- **Atomic commit** = builds and starts successfully. If a change must be split into
  non-atomic commits (e.g. code moves), merge with `--no-ff` so
  `git bisect --first-parent` only sees atomic ones.
- Isolate whitespace/indentation-only changes and pure code moves into their own
  commits to keep diffs reviewable.
- Commit message convention: prefix the title with the file basename when a single file
  changed — e.g. `mode/blocker: Short description of the change`, then a body explaining why.
- Direct pushes to target branches are for maintainers' trivial changes only.
  Agents: open PRs with the template (summary, `Fixes #…`, checklist filled honestly).

## 9. Local-only files — do not commit, do not move

- `codemap-private/` contains local analysis documents (codemap, reports, issue audits).
  It is excluded via **`.git/info/exclude`** (a per-clone file, not tracked): agents must
  not `git add -f` it, must not delete the exclude entry, must not copy its contents into
  tracked paths, and must not reference it from code or shipped docs. It may not exist on
  a fresh clone — never assume its presence in instructions; this `AGENTS.md` is
  self-contained by design. Likewise `./ocicl/`, build artifacts, `*.fasl`, `manual.html`
  are generated outputs (`.gitignore`), never edited or committed.
- This `AGENTS.md` itself sits at the repo root so agent harnesses discover it. Whether it
  is committed is a maintainer decision; if the maintainer chooses to keep it local, add
  `AGENTS.md` to `.git/info/exclude` alongside `codemap-private/` — do not delete the file.

## 10. Known pitfalls (learned the hard way — check before debugging)

- Switching `*renderer*` at runtime is broken upstream (see `global.lisp` TODO):
  change renderer by rebuilding the image, not by rebinding.
- `define-configuration` does not retroactively change existing instances.
  Reopening/recreating the buffer is the way to see new defaults.
- Mode lookup: `find-mode` prefers exact class-name match, else first subclass instance;
  multiple matches only log at debug level. Disabled modes stay in the `modes` list with
  `enabled-p` nil (known upstream TODO) — filter with `enabled-modes`, don't assume removal.
- `repeat-mode` and `visual-mode` tests are commented out in `nyxt.asd`
  (`tests/mode/repeat.lisp`, `tests/mode/visual.lisp` TODOs): enabling either has hidden
  prompt/hint initialization coupling — fix the coupling, don't just uncomment.
- Document model updates are throttled by element-count delta
  (`document-model-delta-threshold`, default 10): a stale `document-model` is usually
  the throttle, not a missing reload. Force with `:use-cached-p nil` semantics upstream.
- Startup config errors are deliberately non-fatal in the binary (logged + shown in a
  window); under the REPL the same code goes to the debugger. Different behavior is by design.
- Engine-originated calls arriving before the view exists (CEF startup races) are a
  recurring bug class — guard async callbacks against dead/missing views instead of
  assuming prompt/page views are live.
- A `defmethod` specializing on a renderer class must be placed **after** that class's
  `define-class` in the file: an earlier method makes the fasl fail to load with
  `CLASS-NOT-FOUND`, even though compilation succeeds.
- When resolving a buffer from the `lisp:` scheme, use `buffer-get` (all buffers), not
  `internal-buffer-list` (internal pages and auxiliary buffers only) — the latter
  silently drops callbacks registered on regular web buffers.
- CEF cannot intercept top-level `mailto:` navigations (the request decider never sees
  them), and cross-origin `fetch`/image beacons to custom schemes are blocked before
  reaching the scheme handler. Don't design features around them without upstream
  cl-cef support.
- `make check` exits 0 even when tests fail (nasdf's `perform` only prints); always read
  the Test Summary lines, never trust the exit code alone.
- Under WSL, `/tmp` is a tmpfs that disappears between invocations when the distro
  instance stops; keep build inputs in `$HOME`.
- Don't chain DOM calls whose intermediate returns void: `(ps:chain el (focus) (select))`
  compiles to `el.focus().select()`, and `focus()` returns undefined, so the second
  call throws TypeError (same for `scroll-into-view` after setters). Use separate forms.
- `nyxt-identifier` attributes are only (re)assigned when the document model updates;
  elements inserted by page scripts may lack them. For cross-JS-call targeting of such
  elements, tag them with a private attribute instead of `nyxt/dom:get-nyxt-id`.
- `nyxt/ps:lisp-eval` callbacks may take zero or one argument: one-argument callbacks
  receive the URL query alist (see `lisp-url`); zero-argument ones are unchanged.
  The `lisp:` scheme resolves buffers with `buffer-get` (all buffers).
