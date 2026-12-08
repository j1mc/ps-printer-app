## What does this change?

One or two sentences.

## Why?

Closes #

## Verification

CI runs all of these on x86_64 and AArch64. Tick what you ran yourself.

- [ ] `make test` passes
- [ ] `just validate` passes
- [ ] `just build` and then `just verify` pass (needed when the image changes: `ps-printer-app.c`, `Makefile`, `elements/`, `include/`, `junction-files/`, `project.conf`, `patches/` or `files/`)
- [ ] Docs, tests or CI only (no image rebuild needed)

## Checklist

- [ ] The PR title follows Conventional Commits (`fix:`, `feat:`, `docs:`, `chore:`, `test:`, `ci:`)
- [ ] Every commit is signed off (`git commit -s`)
- [ ] A behaviour change comes with a test in `tests/`
