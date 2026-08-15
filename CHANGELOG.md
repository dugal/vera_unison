# Changelog

## [Unreleased]

## [v2.1.0] - 2026-08-14

### Added
- First public release: vera_unison is now available as a public GitHub repository and installable from a public Homebrew tap. No command-line changes -- this adds a distribution channel.
- `vera create` and `vera mount` accept `--stdin`: the container password is read as one line from standard input (with `$VERA_PASSWORD` as an environment fallback) and forwarded to VeraCrypt via its own `--stdin` flag, so the secret never appears on a command line, in `ps`, or in `-D`/`-E` debug output. Under `--stdin`, mount also proceeds without its per-container y/n prompt so the flow runs unattended. Both tools still prompt interactively by default.
- `vera selftest --full`: a new opt-in tier that drives a real `create -> mount -> sync -> unmount` cycle over a throwaway ~10MB VeraCrypt container in an isolated temp `$HOME` (password supplied via `--stdin`), asserting each stage. It requires VeraCrypt, macFUSE, and non-interactive sudo (run `sudo -v` first) and skips cleanly (exit 0) when any is unavailable, so it never breaks a clean-container install gate. Fully isolated and self-cleaning; `--keep` retains the scratch dir.

### Changed
- Reconciled the README's self-test claims with actual behavior: the "whole pipeline" claim is now tied to `vera selftest --full`, while the default `vera selftest` is described as the live-Unison sync smoke (VeraCrypt mocked, no sudo). Documents both tiers and the `--stdin` password passthrough. A new `tests/verification/vu_063_full_pipeline.sh` doc-to-behavior drift gate keeps the two aligned.
