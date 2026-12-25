# Changelog

## Unreleased

- The order code fixture declares its unique code as a single-field
  conflict target. Child reads still check the tenant.
- Selecto and the two test adapters are pinned to a commit, and a sibling checkout is
  chosen by the same environment variables as in the other packages.
